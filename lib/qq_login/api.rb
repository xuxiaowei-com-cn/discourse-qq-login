# frozen_string_literal: true

require "faraday"
require "json"
require "uri"

module QqLogin
  # QQ 互联 OpenAPI 客户端（APP 内登录用）。
  #
  # 安卓 / iOS 与鸿蒙拿到的凭证不同：
  #   * 安卓 / iOS：QQ SDK 在 App 内直接返回 access_token + openid，服务端调用
  #     /oauth2.0/me 校验 token，并检查返回的 client_id 是否等于移动应用 APP ID；
  #   * 鸿蒙：QQ HarmonyOS SDK 只返回一次性 authCode，服务端用移动应用 APP ID / APP Key
  #     调 /oauth2.0/token 换取 access_token，再走同一套 /oauth2.0/me 校验。
  #
  # 这里不请求昵称 / 头像：APP 内登录只需要 unionid / openid 定位已绑定的论坛用户。
  # 与网页扫码策略 lib/omniauth/strategies/qq.rb 保持同样的 QQ 兼容处理：
  #   * token 接口是 GET，fmt=json 才是 JSON，否则是 query string；
  #   * /oauth2.0/me 默认返回 JSONP，需要剥掉 callback(...) 外壳；
  #   * 没有 unionID 权限时 QQ 返回 100048，自动退回只取 openid。
  class Api
    class Error < StandardError
      attr_reader :reason

      def initialize(reason, message = nil)
        @reason = reason
        super(message.presence || reason.to_s)
      end
    end

    Identity = Struct.new(:client_id, :openid, :unionid, keyword_init: true)

    TOKEN_URL = "https://graph.qq.com/oauth2.0/token"
    ME_URL = "https://graph.qq.com/oauth2.0/me"
    TIMEOUT = 10
    OPEN_TIMEOUT = 5

    def initialize(client_id:, client_secret: nil)
      @client_id = client_id.to_s
      @client_secret = client_secret.to_s
    end

    # 用鸿蒙 SDK 返回的 authCode 换 access_token。
    # 鸿蒙移动应用必须配置 APP Key；安卓 / iOS 通常直接给 access_token，不走这里。
    def exchange_code(code)
      raise Error.new(:code_missing) if code.to_s.empty?

      response =
        http.get("/oauth2.0/token") do |req|
          req.params["grant_type"] = "authorization_code"
          req.params["client_id"] = @client_id
          req.params["client_secret"] = @client_secret
          req.params["code"] = code.to_s
          req.params["fmt"] = "json"
        end
      data = parse_token_body(response.body)

      if !response.success? || data["access_token"].blank? || data["error"].present?
        message =
          data["error_description"].presence || data["error"].presence ||
            "QQ token request failed"
        # 只记录 QQ 返回的错误码与描述，绝不记录 code / access_token / secret。
        log_warn("token request failed: status=#{response.status} error=#{data["error"]} #{message}")
        raise Error.new(:invalid_code, message)
      end

      data["access_token"].to_s
    rescue Faraday::Error => e
      log_warn("token request error: #{e.class}: #{e.message}")
      raise Error.new(:connection_error, e.message)
    end

    # 校验 access_token 并返回 QQ 身份。
    # 返回的 client_id 是 token 所属应用的 APP ID，调用方必须与自己平台配置的
    # APP ID 对比，防止拿其他 QQ 应用的 token 来登录。
    def identity(access_token)
      raise Error.new(:token_missing) if access_token.to_s.empty?

      data = request_identity(access_token, unionid: true)

      # 没有 unionID 权限时 QQ 返回 100048，这时退回只取 openid。
      if data["openid"].blank? && data["error"].present?
        log_warn(
          "unionid unavailable, retrying without unionid: error=#{data["error"]} #{data["error_description"]}",
        )
        data = request_identity(access_token, unionid: false)
      end

      if data["openid"].blank? || data["error"].present?
        message =
          data["error_description"].presence || data["error"].presence ||
            "QQ openid request failed"
        log_warn("openid request failed: error=#{data["error"]} #{message}")
        raise Error.new(:invalid_token, message)
      end

      Identity.new(
        client_id: data["client_id"].to_s.strip,
        openid: data["openid"].to_s.strip,
        unionid: data["unionid"].to_s.strip.presence,
      )
    rescue Faraday::Error => e
      log_warn("openid request error: #{e.class}: #{e.message}")
      raise Error.new(:connection_error, e.message)
    end

    private

    def request_identity(access_token, unionid:)
      response =
        http.get("/oauth2.0/me") do |req|
          req.params["access_token"] = access_token.to_s
          req.params["fmt"] = "json"
          req.params["unionid"] = "1" if unionid
        end
      parse_json_or_jsonp(response.body)
    end

    def http
      @http ||=
        Faraday.new("https://graph.qq.com") do |conn|
          conn.options.timeout = TIMEOUT
          conn.options.open_timeout = OPEN_TIMEOUT
        end
    end

    # QQ 在 fmt=json 时应返回 JSON；个别情况下仍可能拿到 query string。
    def parse_token_body(body)
      data = parse_json_or_jsonp(body)
      return data if data["access_token"].present? || data["error"].present?

      URI.decode_www_form(body.to_s.strip).to_h
    rescue ArgumentError
      {}
    end

    # 兼容 callback( {...} ); / callback({...}); 形式的 JSONP。
    def parse_json_or_jsonp(body)
      text = body.to_s.strip
      if (match = text.match(/\A\s*callback\s*\(\s*(.*?)\s*\)\s*;?\s*\z/m))
        text = match[1]
      end
      JSON.parse(text)
    rescue JSON::ParserError
      {}
    end

    def log_warn(message)
      Rails.logger.warn("[qq-login] #{message}")
    rescue StandardError
      nil
    end
  end
end
