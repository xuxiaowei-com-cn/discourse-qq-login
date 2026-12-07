# frozen_string_literal: true

require "digest"
require "securerandom"

module QqLogin
  # 原生 App（安卓 / 鸿蒙 / iOS）使用的登录接口。
  #
  # 与网页扫码登录的区别：App 不打开浏览器，而是用 QQ SDK 拉起授权：
  #   * 安卓 / iOS：SDK 直接返回 access_token + openid；
  #   * 鸿蒙：SDK 返回一次性 authCode，由插件用移动应用的 APP ID / APP Key
  #     在服务端换取 access_token。
  #
  # 三个平台共用一套移动应用凭证；平台开关只决定该平台是否允许走 APP 内登录。
  # 插件校验 token 属于该移动应用后，按 unionid（优先）或 openid 找
  # **已经绑定 QQ** 的论坛用户，再签发用户 API Key。不自动注册、不按邮箱关联。
  #
  # 这里刻意不使用 requires_plugin：它会根据 enabled_site_setting
  # （qq_login_enabled）把整个控制器 404，App 就无法区分「装了插件但没开」
  # 与「没装插件」。status 始终返回 200；challenge/create 在对应平台未开启时
  # 返回 404。
  class NativeController < ::ApplicationController
    PLUGIN_NAME = "discourse-qq-login"
    VERSION = "0.3.0"
    PLATFORMS = %w[android harmony ios].freeze

    # authCode 是一次性授权码，按哈希做 10 分钟重放缓存；access_token 是可重复使用的
    # bearer token（QQ SDK 会缓存并在重试 / 另一台设备上复用），不能按 token 拒绝。
    PROOF_TTL = 10.minutes

    class ProofError < StandardError
      attr_reader :code, :status

      def initialize(code, status)
        @code = code
        @status = status
        super(code)
      end
    end

    skip_before_action :verify_authenticity_token, raise: false
    skip_before_action :check_xhr, raise: false
    skip_before_action :preload_json, raise: false
    # 这些接口本来就是给未登录的原生 App 调用的：login_required 站点也必须能取
    # status/challenge，否则 App 无法完成登录。真正的身份校验在 create 里按 QQ
    # 身份查已绑定用户并检查账号状态。
    skip_before_action :redirect_to_login_if_required, raise: false
    skip_before_action :block_if_requires_login, raise: false
    skip_before_action :redirect_to_profile_if_required, raise: false

    before_action :ensure_native_enabled, only: %i[challenge create]

    def status
      platforms = PLATFORMS.to_h { |platform| [platform, platform_status(platform)] }
      requested = params[:platform].to_s
      app_id =
        if PLATFORMS.include?(requested) && platform_enabled?(requested)
          app_client_id
        else
          ""
        end

      render json: {
        plugin: PLUGIN_NAME,
        version: VERSION,
        # 总开关打开，且至少一个渠道（网页扫码或 APP 内登录）可用。
        enabled: web_enabled? || platforms.values.any? { |item| item[:enabled] },
        # 任意一个平台的 APP 内登录可用。App 也可以按 platforms[<平台>] 精确判断。
        native: platforms.values.any? { |item| item[:enabled] },
        web: web_enabled?,
        bound_only: true,
        # 传 ?platform=android|harmony|ios 时，直接返回该平台可用的 QQ APP ID。
        app_id: app_id,
        platforms: platforms,
      }
    end

    def challenge
      return render_error("qq_login.rate_limited", 429) if challenge_rate_limited?

      nonce = SecureRandom.hex(32)
      Discourse.cache.write(nonce_cache_key(nonce), true, expires_in: 5.minutes)
      render json: { nonce: nonce, expires_in: 300 }
    end

    def create
      return render_error("qq_login.rate_limited", 429) if create_rate_limited?

      nonce = params[:nonce].to_s
      unless valid_nonce?(nonce) && Discourse.cache.read(nonce_cache_key(nonce))
        return render_error("qq_login.nonce_mismatch", 422)
      end
      # 一次性消费：验签失败也不允许同一个 nonce 再试。
      Discourse.cache.delete(nonce_cache_key(nonce))

      platform = params[:platform].to_s
      return render_error("qq_login.invalid_platform", 422) unless PLATFORMS.include?(platform)
      unless platform_enabled?(platform)
        return render_error("qq_login.platform_disabled", 404)
      end

      access_token, proof = access_token_for(platform)
      identity = api_for.identity(access_token)
      verify_identity!(identity, platform)

      # 只有鸿蒙的 authCode 是一次性凭证，验证通过后再标记重放：网络抖动时可以重试，
      # 成功登录过的 code 在 10 分钟内不能再次换 key。
      # Android / iOS 直接给 access_token：它是可重复使用的 bearer token，QQ SDK 会缓存并
      # 在重试 / 同一账号的另一台设备上复用；按 token 拒绝会让手机和模拟器互相顶掉。
      if proof.start_with?("code:")
        replay_key = proof_replay_cache_key(platform, proof)
        return render_error("qq_login.token_replayed", 409) if Discourse.cache.read(replay_key)
        Discourse.cache.write(replay_key, true, expires_in: PROOF_TTL)
      end

      uid = identity.unionid.presence || identity.openid
      return render_error("qq_login.rate_limited", 429) if subject_rate_limited?(uid)

      association = find_association(identity)
      if association.nil? || association.user.nil?
        return render_not_linked(identity)
      end

      user = association.user
      return render_error("qq_login.suspended", 403) if user.respond_to?(:suspended?) && user.suspended?

      # 默认遵守 must_approve_users；未激活或待审核的账号不允许 APP 一键登录。
      approval_ok = !user.respond_to?(:approved?) || user.approved?
      unless user.active? && approval_ok
        return render_error("qq_login.pending_approval", 403)
      end

      # Discourse 的 2FA 判断在 SecondFactorManager：User 没有 second_factor_enabled?，
      # 旧写法会被 respond_to? 跳过，等于不校验 2FA。
      second_factor_enabled =
        if user.respond_to?(:has_any_second_factor_methods_enabled?)
          user.has_any_second_factor_methods_enabled?
        elsif user.respond_to?(:second_factor_enabled?)
          user.second_factor_enabled?
        else
          false
        end
      if second_factor_enabled
        return render_error("qq_login.second_factor_required", 403)
      end

      encrypted = QqLogin::UserApiKeyIssuer.new(user: user, params: params).issue
      render json: { payload: encrypted }
    rescue ProofError => e
      render_error(e.code, e.status)
    rescue QqLogin::Api::Error => e
      Rails.logger.warn("[qq-login] identity rejected: #{e.reason} #{e.message}")
      case e.reason
      when :invalid_code
        render_error("qq_login.invalid_code", 401)
      when :invalid_token, :client_mismatch, :openid_mismatch
        render_error("qq_login.invalid_token", 401)
      when :connection_error
        render_error("qq_login.connection_error", 502)
      else
        render_error("qq_login.#{e.reason}", 422)
      end
    rescue QqLogin::UserApiKeyIssuer::Error => e
      Rails.logger.warn("[qq-login] API key issue failed: #{e.reason}")
      render_error("qq_login.#{e.reason}", 422)
    rescue StandardError => e
      Rails.logger.error("[qq-login] native login failed: #{e.class}: #{e.message}")
      render_error("qq_login.internal", 500)
    end

    private

    def plugin_enabled?
      SiteSetting.qq_login_enabled?
    end

    def web_enabled?
      plugin_enabled? &&
        SiteSetting.qq_login_client_id.present? &&
        SiteSetting.qq_login_client_secret.present?
    end

    def native_enabled?
      PLATFORMS.any? { |platform| platform_enabled?(platform) }
    end

    def platform_enabled?(platform)
      return false unless plugin_enabled?
      return false unless platform_switch_enabled?(platform)
      return false if app_client_id.blank?
      # 鸿蒙 SDK 只返回 authCode，服务端必须用 APP Key 换 token；
      # 安卓 / iOS 直接给 access_token 时不需要 APP Key。
      return false if platform == "harmony" && app_client_secret.blank?

      true
    end

    def platform_switch_enabled?(platform)
      case platform
      when "android"
        SiteSetting.qq_login_android_enabled?
      when "harmony"
        SiteSetting.qq_login_harmony_enabled?
      when "ios"
        SiteSetting.qq_login_ios_enabled?
      else
        false
      end
    end

    # APP 内登录的安卓 / 鸿蒙 / iOS 共用一套移动应用凭证。
    def app_client_id
      SiteSetting.qq_login_app_client_id.to_s.strip
    end

    def app_client_secret
      SiteSetting.qq_login_app_client_secret.to_s.strip
    end

    def platform_status(platform)
      enabled = platform_enabled?(platform)
      {
        enabled: enabled,
        app_id: enabled ? app_client_id : "",
      }
    end

    def ensure_native_enabled
      render_error("qq_login.disabled", 404) unless native_enabled?
    end

    # 返回 [access_token, 用于重放缓存的原始凭证]。
    # 优先使用 code（鸿蒙），其次才是安卓 / iOS 直接给的 access_token。
    def access_token_for(platform)
      code = params[:code].to_s
      if code.present?
        secret = app_client_secret
        raise ProofError.new("qq_login.secret_missing", 422) if secret.blank?

        token = api_for.exchange_code(code)
        return [token, "code:#{code}"]
      end

      token = params[:access_token].to_s
      raise ProofError.new("qq_login.token_missing", 422) if token.empty?

      [token, "token:#{token}"]
    end

    def api_for
      QqLogin::Api.new(client_id: app_client_id, client_secret: app_client_secret)
    end

    def verify_identity!(identity, platform)
      expected_client_id = app_client_id
      if identity.client_id.blank? || identity.client_id != expected_client_id
        Rails.logger.warn(
          "[qq-login] token client_id mismatch on #{platform}: expected=#{expected_client_id} actual=#{identity.client_id}",
        )
        raise QqLogin::Api::Error.new(:client_mismatch)
      end

      submitted_openid = params[:openid].to_s
      if submitted_openid.present? && submitted_openid != identity.openid
        Rails.logger.warn("[qq-login] openid mismatch for client_id=#{expected_client_id}")
        raise QqLogin::Api::Error.new(:openid_mismatch)
      end
    end

    # unionid 是跨网站应用 / 移动应用的统一身份，优先使用；
    # 没有 unionID 权限时退回当前 App 的 openid。
    # unionid 可用但还没建立关联时，再试一次 openid，兼容早期只有 openid 的关联记录。
    def find_association(identity)
      uid = identity.unionid.presence || identity.openid
      association = UserAssociatedAccount.find_by(provider_name: "qq", provider_uid: uid)
      return association if association.present?
      return nil if identity.unionid.blank? || identity.openid.blank?

      UserAssociatedAccount.find_by(provider_name: "qq", provider_uid: identity.openid)
    end

    def render_not_linked(identity)
      render json: {
               error: "qq_login.not_linked",
               unionid: identity.unionid.present?,
               web: web_enabled?,
             },
             status: 409
    end

    def valid_nonce?(nonce)
      nonce.match?(/\A[0-9a-f]{64}\z/)
    end

    def nonce_cache_key(nonce)
      "qq_login:nonce:#{nonce}"
    end

    def proof_replay_cache_key(platform, proof)
      "qq_login:proof:#{Digest::SHA256.hexdigest("#{platform}:#{proof}")}"
    end

    # 每个 IP 每分钟最多取 30 个 challenge；缓存不可用时只记一次、不阻断登录。
    def challenge_rate_limited?
      rate_limited?(prefix: "qq_login:challenge_rate", limit: 30, period: 1.minute)
    end

    # 每个 IP 每 10 分钟最多 20 次 create，防止被用来刷 QQ 接口。
    def create_rate_limited?
      rate_limited?(prefix: "qq_login:create_rate", limit: 20, period: 10.minutes)
    end

    # 同一个 QQ 身份每 10 分钟最多 10 次；防止拿到有效 token 后反复签发。
    def subject_rate_limited?(uid)
      return false if uid.to_s.empty?

      rate_limited?(prefix: "qq_login:create_rate_subject:#{Digest::SHA256.hexdigest(uid)}", limit: 10, period: 10.minutes)
    end

    def rate_limited?(prefix:, limit:, period:)
      bucket = Time.now.to_i / period.to_i
      key = "#{prefix}:#{request.remote_ip}:#{bucket}"
      count = Discourse.cache.read(key).to_i + 1
      Discourse.cache.write(key, count, expires_in: period)
      count > limit
    rescue StandardError
      false
    end

    def render_error(code, status)
      render json: { error: code }, status: status
    end
  end
end
