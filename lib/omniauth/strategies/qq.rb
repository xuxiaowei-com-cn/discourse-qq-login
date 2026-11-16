# frozen_string_literal: true

require "omniauth-oauth2"
require "faraday"
require "json"
require "uri"

# QQ 互联（QQ Connect）OAuth 2.0 扫码登录策略。
#
# QQ 互联和标准 OAuth 2.0 有几处差异：
#   * token 用 GET 换取，加 fmt=json 才返回 JSON（否则是 query string）
#   * openid 通过 /oauth2.0/me 获取，默认返回 `callback( {...} );` 形式的 JSONP
#   * 用户信息要额外带 oauth_consumer_key（= App ID）和 openid
#
# 流程：
#   1. 跳转授权页 https://graph.qq.com/oauth2.0/authorize
#      ?response_type=code&client_id=<APP ID>&redirect_uri=...&state=...&scope=get_user_info
#   2. 回调拿到 code，GET https://graph.qq.com/oauth2.0/token?fmt=json
#      换取 access_token
#   3. GET https://graph.qq.com/oauth2.0/me?fmt=json 拿到 openid
#   4. GET https://graph.qq.com/user/get_user_info?fmt=json 拿到昵称和头像
#   5. 用 openid 建立/关联 Discourse 账号
#
# Docs:
#   https://wiki.connect.qq.com/使用authorization_code获取access_token
#   https://wiki.connect.qq.com/get_user_info
class OmniAuth::Strategies::Qq < ::OmniAuth::Strategies::OAuth2
  option :name, "qq"

  AUTHORIZE_URL = "https://graph.qq.com/oauth2.0/authorize"
  TOKEN_URL = "https://graph.qq.com/oauth2.0/token"
  OPENID_URL = "https://graph.qq.com/oauth2.0/me"
  USERINFO_URL = "https://graph.qq.com/user/get_user_info"
  DEFAULT_SCOPE = "get_user_info"

  def client
    ::OAuth2::Client.new(
      options.client_id,
      options.client_secret,
      site: "https://graph.qq.com",
      authorize_url: AUTHORIZE_URL,
      token_url: "/oauth2.0/token",
    )
  end

  def request_phase
    # authorize_params 会生成并保存 state，只能调用一次
    params = authorize_params.dup
    params[:response_type] = "code"
    params[:client_id] = options.client_id
    params[:redirect_uri] = callback_url

    query = URI.encode_www_form(params).gsub("+", "%20")
    redirect "#{AUTHORIZE_URL}?#{query}"
  end

  def authorize_params
    super.tap do |params|
      params[:client_id] = options.client_id
      params[:scope] = qq_scope
    end
  end

  def build_access_token
    code = request.params["code"].to_s
    raise CallbackError.new(:missing_code, "Missing QQ authorization code") if code.blank?

    response = http.get("/oauth2.0/token") do |req|
      req.params["grant_type"] = "authorization_code"
      req.params["client_id"] = options.client_id.to_s
      req.params["client_secret"] = options.client_secret.to_s
      req.params["code"] = code
      req.params["redirect_uri"] = callback_url
      req.params["fmt"] = "json"
    end
    data = parse_token_body(response.body)

    unless response.success? && data["access_token"].present? && data["error"].blank?
      message =
        data["error_description"].presence || data["error"].presence ||
          "QQ token request failed"
      log_warn("token request failed: status=#{response.status} error=#{data["error"]} #{message}")
      raise CallbackError.new(:qq_token_error, message)
    end

    ::OAuth2::AccessToken.from_hash(
      client,
      access_token: data["access_token"],
      refresh_token: data["refresh_token"],
      expires_in: data["expires_in"],
    )
  rescue Faraday::Error => e
    log_warn("token request error: #{e.class}: #{e.message}")
    raise CallbackError.new(:qq_connection_error, e.message)
  end

  # 身份标识优先 unionid（需在 QQ 互联申请 unionID 接口调用权限，
  # 否则 /oauth2.0/me 会返回 100048，插件会自动退回只用 openid）。
  uid do
    raw = raw_info
    raw["unionid"].presence || raw["openid"]
  end

  info do
    raw = raw_info

    {
      nickname: raw["nickname"],
      name: raw["nickname"],
      image: raw["figureurl_qq_2"].presence || raw["figureurl_qq_1"].presence || raw["figureurl"],
      # QQ 互联不返回邮箱
      email: raw["email"],
    }
  end

  extra do
    raw = raw_info
    { "raw_info" => raw, "openid" => raw["openid"], "unionid" => raw["unionid"] }
  end

  def raw_info
    return @raw_info if defined?(@raw_info)

    identity = fetch_identity
    openid = identity["openid"]
    @raw_info =
      fetch_user_info(openid).merge(
        "openid" => openid,
        "unionid" => identity["unionid"],
      )
  end

  def callback_url
    full_host + callback_path
  end

  private

  # 返回 {"openid" => ..., "unionid" => ...}
  def fetch_identity
    data = request_identity(unionid: true)

    # 没有 unionID 权限时 QQ 会返回 100048，这时退回只取 openid
    if data["openid"].blank? && data["error"].present?
      log_warn(
        "unionid unavailable, retrying without unionid: error=#{data["error"]} #{data["error_description"]}",
      )
      data = request_identity(unionid: false)
    end

    if data["openid"].present? && data["error"].blank?
      { "openid" => data["openid"], "unionid" => data["unionid"].presence }
    else
      message =
        data["error_description"].presence || data["error"].presence ||
          "QQ openid request failed"
      log_warn("openid failed: error=#{data["error"]} #{message}")
      raise CallbackError.new(:qq_openid_error, message)
    end
  end

  def request_identity(unionid:)
    response = http.get("/oauth2.0/me") do |req|
      req.params["access_token"] = access_token.token
      req.params["fmt"] = "json"
      req.params["unionid"] = "1" if unionid
    end
    parse_json_or_jsonp(response.body)
  rescue Faraday::Error => e
    log_warn("openid request error: #{e.class}: #{e.message}")
    raise CallbackError.new(:qq_connection_error, e.message)
  end

  def fetch_user_info(openid)
    response = http.get("/user/get_user_info") do |req|
      req.params["access_token"] = access_token.token
      req.params["oauth_consumer_key"] = options.client_id.to_s
      req.params["openid"] = openid
      req.params["fmt"] = "json"
    end
    data = parse_json_or_jsonp(response.body)

    if response.success? && data["ret"].to_i.zero?
      data
    else
      message = data["msg"].presence || "QQ userinfo request failed"
      log_warn("userinfo failed: status=#{response.status} ret=#{data["ret"]} #{message}")
      raise CallbackError.new(:qq_userinfo_error, message)
    end
  rescue Faraday::Error => e
    log_warn("userinfo request error: #{e.class}: #{e.message}")
    raise CallbackError.new(:qq_connection_error, e.message)
  end

  def http
    @http ||=
      Faraday.new("https://graph.qq.com") do |conn|
        conn.options.timeout = 10
        conn.options.open_timeout = 5
      end
  end

  # 最小权限：扫码登录只需要 get_user_info
  def qq_scope
    scopes =
      SiteSetting.qq_login_scope.to_s.split(/[\s,]+/).map(&:strip).reject(&:empty?).uniq

    scopes.empty? ? DEFAULT_SCOPE : scopes.join(",")
  end

  # QQ 在 fmt=json 时应返回 JSON；个别情况下仍可能拿到 query string
  def parse_token_body(body)
    data = parse_json_or_jsonp(body)
    return data if data["access_token"].present? || data["error"].present?

    URI.decode_www_form(body.to_s.strip).to_h
  rescue ArgumentError
    {}
  end

  # 兼容 callback( {...} ); / callback({...}); 形式的 JSONP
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
