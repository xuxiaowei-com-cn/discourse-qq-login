# frozen_string_literal: true

module QqLogin
  class Authenticator < ::Auth::ManagedAuthenticator
    def name
      "qq"
    end

    def display_name
      I18n.t("qq_login.name", default: "QQ")
    end

    def provider_url
      "https://im.qq.com"
    end

    def enabled?
      SiteSetting.qq_login_enabled? &&
        SiteSetting.qq_login_client_id.present? &&
        SiteSetting.qq_login_client_secret.present?
    end

    def register_middleware(omniauth)
      omniauth.provider :qq,
                        setup: lambda { |env|
                          strategy = env["omniauth.strategy"]
                          strategy.options[:client_id] = SiteSetting.qq_login_client_id
                          strategy.options[:client_secret] = SiteSetting.qq_login_client_secret
                        }
    end

    # QQ 互联不返回邮箱，注册时需要用户自行填写并验证。
    def primary_email_verified?(auth_token)
      false
    end

    # 允许已登录用户把 QQ 绑定到自己的论坛账号（「偏好设置 → 关联账号」或登录后访问
    # /auth/qq）。APP 内登录只认这条关联，不会自动注册或按邮箱关联。
    def can_connect_existing_user?
      true
    end
  end
end
