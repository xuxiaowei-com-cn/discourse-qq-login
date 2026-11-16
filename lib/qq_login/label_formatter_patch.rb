# frozen_string_literal: true

module QqLogin
  # Discourse 会把设置名按单词首字母大写展示，qq_login_enabled 会显示成
  # "Qq login enabled"。这里只修正本插件设置开头的 "Qq" 为 "QQ"，
  # 其他设置不受影响。
  module LabelFormatterPatch
    def humanized_name(setting)
      name = super
      return name unless setting.to_s.start_with?("qq_login_")

      name.sub(/\AQq\b/, "QQ")
    end
  end
end
