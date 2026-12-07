# frozen_string_literal: true

# name: discourse-qq-login
# about: 允许用户使用 QQ（QQ 互联）登录 Discourse：桌面端使用网站应用扫码登录，安卓 / 鸿蒙 / iOS App 内使用 QQ SDK 授权登录（可分别开关）。
# version: 0.4.1
# authors: 徐晓伟<xuxiaowei@xuxiaowei.com.cn>
# url: https://cnb.cool/xuxiaowei.com.cn/discourse-qq-login

require_relative "lib/qq_login/authenticator"
require_relative "lib/qq_login/api"
require_relative "lib/qq_login/user_api_key_issuer"
require_relative "lib/omniauth/strategies/qq"

register_svg_icon "qq" if respond_to?(:register_svg_icon)

enabled_site_setting :qq_login_enabled

auth_provider title_setting: "qq_login_button_title",
              icon: "qq",
              authenticator: QqLogin::Authenticator.new

# 后台设置页会把设置名人类化（qq_login_enabled 会显示成 "Qq login enabled"）。
# 这里把 "qq" 注册进 Discourse 自己的缩写表，使其显示为 "QQ"。
# 不覆写 humanized_name：discourse 4.0 把签名改成了
# humanized_name(setting, unit: nil)，旧补丁会报 wrong number of arguments。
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
    if formatter.const_defined?(:HUMANIZED_ACRONYMS) &&
         !formatter::HUMANIZED_ACRONYMS.include?("qq")
      acronyms = formatter::HUMANIZED_ACRONYMS
      # Set 是 frozen 的，只能整体替换；先删再设，避免 already initialized constant 警告。
      formatter.send(:remove_const, :HUMANIZED_ACRONYMS)
      formatter.const_set(:HUMANIZED_ACRONYMS, acronyms.dup.add("qq").freeze)
    end
  rescue NameError => e
    # core 没有这个常量时只影响显示（仍是 "Qq login enabled"），不影响其他功能。
    Rails.logger.warn("[qq-login] QQ acronym injection skipped: #{e.message}")
  end
end
