# frozen_string_literal: true

# name: discourse-qq-login
# about: 允许用户使用 QQ（QQ 互联）登录 Discourse：桌面端使用网站应用扫码登录，安卓 / 鸿蒙 / iOS App 内使用 QQ SDK 授权登录（可分别开关）。
# version: 0.4.0
# authors: 徐晓伟<xuxiaowei@xuxiaowei.com.cn>
# url: https://cnb.cool/xuxiaowei.com.cn/discourse-qq-login

require_relative "lib/qq_login/authenticator"
require_relative "lib/qq_login/api"
require_relative "lib/qq_login/user_api_key_issuer"
require_relative "lib/qq_login/label_formatter_patch"
require_relative "lib/omniauth/strategies/qq"

register_svg_icon "qq" if respond_to?(:register_svg_icon)

enabled_site_setting :qq_login_enabled

auth_provider title_setting: "qq_login_button_title",
              icon: "qq",
              authenticator: QqLogin::Authenticator.new

# 后台设置页把设置名自动人类化（qq_login_enabled -> "Qq login enabled"），
# 这里只修正本插件设置的 QQ 大小写。
after_initialize do
  # 插件 app/controllers 下的控制器不会被自动加载，必须显式 require；
  # 否则路由能匹配，但会报 uninitialized constant QqLogin::NativeController（404）。
  # 路径相对于本 plugin.rb（仓库根目录），不是 ../app。
  require_relative "app/controllers/qq_login/native_controller"

  Discourse::Application.routes.append do
    get "/qq-login/status" => "qq_login/native#status"
    post "/qq-login/challenge" => "qq_login/native#challenge"
    post "/qq-login/user-api-key" => "qq_login/native#create"
    post "/qq-login/register" => "qq_login/native#register"
  end

  begin
    formatter = SiteSettings::LabelFormatter
    unless formatter.singleton_class.ancestors.include?(QqLogin::LabelFormatterPatch)
      formatter.singleton_class.prepend(QqLogin::LabelFormatterPatch)
    end
  rescue NameError => e
    Rails.logger.warn("[qq-login] label formatter patch skipped: #{e.message}")
  end
end
