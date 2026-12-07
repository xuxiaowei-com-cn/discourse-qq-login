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
    VERSION = "0.4.1"
    PLATFORMS = %w[android harmony ios].freeze
    REGISTRATION_TICKET_TTL = 10.minutes
    MIN_USERNAME_LENGTH = 3
    SUGGESTED_USERNAME_LENGTH = 20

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
    before_action :ensure_registration_enabled, only: :register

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
        # 未绑定用户在 App 内注册需要 discourse-sms 的手机号验证。
        registration: registration_enabled?,
        bound_only: !registration_enabled?,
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

    # 未绑定 QQ 的用户在 App 内完成注册。
    #
    # 前置：create 返回的 registration_ticket（已校验的 openid / unionid）+
    # discourse-sms 的 registration_token（手机号已验证）+ 邮箱 + 用户名 + 条款勾选。
    # QQ 不返回邮箱，所以这里总是创建 inactive 用户并发 Discourse 确认邮件；
    # 用户点邮件里的链接后再回 App 用 QQ 登录。
    def register
      return render_error("qq_login.rate_limited", 429) if registration_rate_limited?
      return render_error("qq_login.registration_disabled", 404) unless registration_enabled?

      ticket = params[:registration_ticket].to_s
      data = ticket.present? ? Discourse.cache.read(registration_ticket_key(ticket)) : nil
      return render_error("qq_login.registration_expired", 422) if data.nil?

      provider_uid = data["provider_uid"].to_s
      return render_error("qq_login.registration_expired", 422) if provider_uid.empty?
      openid = data["openid"].to_s
      unionid = data["unionid"].to_s

      email = params[:email].to_s.strip.downcase
      return render_error("qq_login.email_required", 422) if email.empty?
      unless EmailAddressValidator.valid_value?(email) && EmailValidator.allowed?(email)
        return render_error("qq_login.email_invalid", 422)
      end
      return render_error("qq_login.email_taken", 422) if User.find_by_email(email).present?

      association =
        UserAssociatedAccount.find_by(provider_name: "qq", provider_uid: provider_uid)
      return render_error("qq_login.already_linked", 409) if association&.user_id.present?

      registration_error = registration_settings_error
      return render_error(registration_error, 403) if registration_error.present?

      sms = validate_sms_registration
      return render_error(sms[:error], sms[:status]) if sms[:error].present?
      phone = sms[:phone]
      challenge = sms[:challenge]
      sms_token = params[:sms_registration_token].to_s

      username = params[:username].to_s.strip
      return render_error("qq_login.username_required", 422) if username.empty?

      collected_fields = collect_user_fields
      return render_error(collected_fields[:error], 422) if collected_fields[:error].present?

      name = params[:name].to_s.strip[0...100]
      user = nil
      approved = false
      ActiveRecord::Base.transaction do
        user =
          User::Action::CreateFromVerifiedEmail.call(
            email: email,
            username: username,
            name: name.presence,
            password: SecureRandom.hex(16),
            ip_address: request.remote_ip,
          )
        raise ActiveRecord::Rollback unless user&.persisted?

        approved = !SiteSetting.must_approve_users? || user.approved?
        user.update!(approved: false, approved_by_id: nil, approved_at: nil) unless approved

        # 把 App 注册页按论坛 UserField 渲染的字段写回用户自定义字段；
        # 必填校验已在 collect_user_fields 里完成。
        collected_fields[:values].each do |field_id, value|
          user.custom_fields["user_field_#{field_id}"] = value
        end
        user.save!

        DiscourseSms::Registration.complete!(
          user,
          {
            challenge_id: challenge.id,
            phone_number: phone,
            token: sms_token,
            ip_address: request.remote_ip,
            user_agent: request.user_agent.to_s.truncate(500),
          },
        )
        raise ActiveRecord::Rollback unless DiscourseSms::PhoneBinding.exists?(user_id: user.id)

        association ||=
          UserAssociatedAccount.find_or_initialize_by(
            provider_name: "qq",
            provider_uid: provider_uid,
          )
        association.user = user
        association.info = (association.info || {}).merge(
          "email" => email,
          "email_verified" => false,
          "openid" => openid,
          "unionid" => unionid,
        )
        association.last_used = Time.zone.now
        association.save!
      end

      unless user&.persisted?
        Rails.logger.warn("[qq-login] registration failed: #{user&.errors&.full_messages&.join("; ")}")
        return render_error(registration_user_error(user), 422)
      end

      Discourse.cache.delete(registration_ticket_key(ticket))

      # QQ 不返回已验证邮箱：创建的是 inactive 用户，发送 Discourse 标准注册确认邮件，
      # 不签发 api_key。用户点邮件里的链接后账号激活，再回 App 用 QQ 登录。
      send_activation_email(user)
      render json: {
               email_confirmation_required: true,
               email: email,
               username: user.username,
             },
             status: 200
    rescue StandardError => e
      Rails.logger.error("[qq-login] registration failed: #{e.class}: #{e.message}")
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
      if registration_enabled?
        ticket = SecureRandom.urlsafe_base64(32)
        Discourse.cache.write(
          registration_ticket_key(ticket),
          {
            "provider_uid" => identity.unionid.presence || identity.openid,
            "openid" => identity.openid,
            "unionid" => identity.unionid,
          },
          expires_in: REGISTRATION_TICKET_TTL,
        )
        return render json: {
                 error: "qq_login.not_linked",
                 unionid: identity.unionid.present?,
                 web: web_enabled?,
                 registration: true,
                 registration_ticket: ticket,
                 email_required: true,
                 email_verified: false,
                 suggested_username: suggested_username(identity.openid),
                 registration_fields: registration_fields,
               },
               status: 409
      end

      render json: {
               error: "qq_login.not_linked",
               unionid: identity.unionid.present?,
               web: web_enabled?,
               registration: false,
             },
             status: 409
    end

    # 是否允许未绑定 QQ 的用户在 App 内注册：需要 discourse-sms 的 App 注册手机号验证。
    def registration_enabled?
      return false unless native_enabled?
      return false unless SiteSetting.qq_login_registration_enabled?
      return false unless defined?(DiscourseSms::Registration)
      return false unless defined?(DiscourseSms::RegistrationChallenge)
      return false unless defined?(DiscourseSms::PhoneNumber)
      return false unless defined?(DiscourseSms::PhoneBinding)
      return false unless SiteSetting.respond_to?(:sms_enabled) && SiteSetting.sms_enabled
      return false unless SiteSetting.respond_to?(:sms_require_phone_on_app_signup)
      return false unless SiteSetting.sms_require_phone_on_app_signup
      return false unless DiscourseSms::Registration.respond_to?(:app_required?)

      DiscourseSms::Registration.app_required?
    rescue StandardError
      false
    end

    def ensure_registration_enabled
      render_error("qq_login.registration_disabled", 404) unless registration_enabled?
    end

    # 论坛注册开关。返回 nil 表示允许；否则返回 qq_login.* 错误码。
    def registration_settings_error
      return "qq_login.registration_disabled" unless SiteSetting.allow_new_registrations
      if SiteSetting.respond_to?(:invite_only?) && SiteSetting.invite_only?
        return "qq_login.invite_only"
      end
      if SiteSetting.respond_to?(:require_invite_code) && SiteSetting.require_invite_code
        return "qq_login.invite_only"
      end
      if SiteSetting.respond_to?(:enable_discourse_connect) && SiteSetting.enable_discourse_connect
        return "qq_login.discourse_connect"
      end

      nil
    end

    # 校验 discourse-sms 的注册 token；返回 { error:, status: } 或 { phone:, challenge: }。
    def validate_sms_registration
      return { error: "qq_login.sms_unavailable", status: 422 } unless defined?(DiscourseSms::Registration)

      phone =
        DiscourseSms::PhoneNumber.normalize(
          params[:sms_phone],
          default_country_code: SiteSetting.sms_default_country_code,
        )
      return { error: "qq_login.phone_invalid", status: 422 } if phone.blank?

      challenge = DiscourseSms::RegistrationChallenge.find_by(phone_number: phone)
      token = params[:sms_registration_token].to_s
      unless challenge&.token_valid?(token)
        return { error: "qq_login.sms_token_invalid", status: 422 }
      end
      if DiscourseSms::PhoneBinding.exists?(phone_number: phone)
        return { error: "qq_login.phone_taken", status: 409 }
      end

      { phone: phone, challenge: challenge }
    end

    # 论坛注册表单展示的 UserField（与 /signup 同一份数据）。App 按它渲染
    # 条款确认、文本等字段，提交时回传 user_fields[<id>]。
    def registration_fields
      UserField
        .where(show_on_signup: true)
        .order(:position)
        .map do |field|
          {
            id: field.id,
            name: field.name,
            description: field.description.to_s,
            field_type: field.field_type,
            required: field.required,
            options: field.user_field_options.map(&:value),
            max_length: field.respond_to?(:max_length) ? field.max_length : nil,
          }
        end
    end

    # 校验 App 提交的 user_fields，返回 { values: { id => value } } 或 { error: ... }。
    def collect_user_fields
      raw = params[:user_fields]
      submitted =
        if raw.respond_to?(:to_unsafe_h)
          raw.to_unsafe_h
        elsif raw.respond_to?(:to_h)
          raw.to_h
        else
          {}
        end

      values = {}
      registration_fields.each do |field|
        raw_value = submitted[field[:id].to_s].to_s.strip
        value = raw_value

        if field[:field_type] == "confirm"
          value = %w[1 true on].include?(raw_value.downcase) ? "1" : "0"
          if field[:required] && value != "1"
            return { error: "qq_login.user_field_required", field: field[:name] }
          end
        elsif field[:required] && value.blank?
          return { error: "qq_login.user_field_required", field: field[:name] }
        end

        if field[:field_type] == "dropdown" && value.present? &&
             !Array(field[:options]).map(&:to_s).include?(value)
          return { error: "qq_login.user_field_invalid", field: field[:name] }
        end
        if field[:max_length].to_i.positive? && value.length > field[:max_length].to_i
          return { error: "qq_login.user_field_invalid", field: field[:name] }
        end

        values[field[:id]] = value
      end

      { values: values }
    end

    def suggested_username(base_value)
      base = base_value.to_s.downcase.gsub(/[^a-z0-9_.-]/, "")
      base = "qq_#{base}" if base.length >= MIN_USERNAME_LENGTH
      base = "qq_user" if base.length < MIN_USERNAME_LENGTH
      base[0, SUGGESTED_USERNAME_LENGTH]
    end

    def registration_user_error(user)
      return "qq_login.registration_failed" if user.nil?

      errors = user.errors
      username_taken =
        errors.of_kind?(:username, :taken) ||
          (errors.details[:username] || []).any? { |detail| %i[taken unique].include?(detail[:error]) } ||
          errors.full_messages_for(:username).any? do |message|
            normalized = message.to_s.downcase
            message.include?("唯一") || normalized.include?("unique") ||
              normalized.include?("taken") || normalized.include?("already been")
          end
      return "qq_login.username_taken" if username_taken
      return "qq_login.username_invalid" if errors.include?(:username)
      return "qq_login.email_taken" if errors.of_kind?(:email, :taken)
      return "qq_login.email_invalid" if errors.include?(:email)

      "qq_login.registration_failed"
    end

    def send_activation_email(user)
      email_token = user.email_tokens.create!(email: user.email, scope: EmailToken.scopes[:signup])
      EmailToken.enqueue_signup_email(email_token)
    rescue StandardError => e
      Rails.logger.warn("[qq-login] activation email failed: #{e.class}: #{e.message}")
    end

    def registration_ticket_key(ticket)
      "qq_login:registration:#{ticket}"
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

    # 每个 IP 每 10 分钟最多 10 次 register。
    def registration_rate_limited?
      rate_limited?(prefix: "qq_login:register_rate", limit: 10, period: 10.minutes)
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
