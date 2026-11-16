# frozen_string_literal: true

# name: discourse-qq-login
# about: 允许用户使用 QQ（QQ 互联）OAuth 2.0 扫码登录到您的 Discourse 论坛。
# version: 0.2.1
# authors: 徐晓伟<xuxiaowei@xuxiaowei.com.cn>
# url: https://cnb.cool/xuxiaowei.com.cn/discourse-qq-login

require_relative "lib/qq_login/authenticator"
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
  begin
    formatter = SiteSettings::LabelFormatter
    unless formatter.singleton_class.ancestors.include?(QqLogin::LabelFormatterPatch)
      formatter.singleton_class.prepend(QqLogin::LabelFormatterPatch)
    end
  rescue NameError => e
    Rails.logger.warn("[qq-login] label formatter patch skipped: #{e.message}")
  end
end
