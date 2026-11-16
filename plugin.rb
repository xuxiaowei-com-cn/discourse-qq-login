# frozen_string_literal: true

# name: discourse-qq-login
# about: 允许用户使用 QQ（QQ 互联）OAuth 2.0 扫码登录到您的 Discourse 论坛。
# version: 0.1.0
# authors: 徐晓伟<xuxiaowei@xuxiaowei.com.cn>
# url: https://cnb.cool/xuxiaowei.com.cn/discourse-qq-login

require_relative "lib/qq_login/authenticator"
require_relative "lib/omniauth/strategies/qq"

register_svg_icon "qq" if respond_to?(:register_svg_icon)

enabled_site_setting :qq_login_enabled

auth_provider title_setting: "qq_login_button_title",
              icon: "qq",
              authenticator: QqLogin::Authenticator.new
