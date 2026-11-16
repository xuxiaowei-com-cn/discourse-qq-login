# Discourse QQ 登录插件

这个插件允许用户使用 QQ（QQ 互联）OAuth 2.0 扫码登录 Discourse。

- 登录入口：`/auth/qq`
- 回调地址：`https://你的论坛域名/auth/qq/callback`
- 身份标识：优先 `unionid`（需申请 unionID 接口调用权限），没有时回退 `openid`
- 用户资料：昵称、头像；QQ 互联不返回邮箱
- 图标：QQ 互联官方物料 `03_qq_symbol.psd`，来源见 [视觉素材下载](https://wiki.connect.qq.com/%e8%a7%86%e8%a7%89%e7%b4%a0%e6%9d%90%e4%b8%8b%e8%bd%bd/)

## 安装

```shell
cd /var/www/discourse/plugins
git clone https://cnb.cool/xuxiaowei.com.cn/discourse-qq-login.git
```

重启容器：

```shell
docker restart discourse-web-1
```

## QQ 互联配置

### 1. 创建网站应用

1. 登录 [QQ 互联](https://connect.qq.com/)；
2. 创建**网站应用**，填写网站名称、简介、网站地址；
3. 提交审核（未审核通过前只能使用部分能力）。

### 2. 获取 APP ID / APP Key

应用管理 → 应用详情 → 基本信息：

- **APP ID**
- **APP Key**（即 App Secret）

### 3. 配置回调地址

应用详情 → 基本信息 → 回调地址，填写：

```text
https://你的论坛域名/auth/qq/callback
```

回调地址必须在应用登记的主域名下，且和 Discourse 实际回调地址完全一致，否则会报 `redirect uri is illegal`。

### 4. 权限

扫码登录只需要 `get_user_info`（默认），用于获取昵称和头像，无需额外申请接口权限。

## Discourse 设置

后台 → 插件 → QQ 登录 → 设置（或 后台 → 设置 → 登录与认证）：

| 设置 | 说明 |
|---|---|
| `qq_login_enabled` | 总开关 |
| `qq_login_client_id` | QQ 互联应用 APP ID |
| `qq_login_client_secret` | QQ 互联应用 APP Key |
| `qq_login_scope` | 授权 scope，多个用逗号分隔，默认 `get_user_info` |
| `qq_login_button_title` | 登录按钮文字，默认「QQ登录」 |

- 总开关打开，并且 APP ID / APP Key 都已填写，登录按钮才会出现。

## 登录流程

```text
点击「QQ登录」
  → https://graph.qq.com/oauth2.0/authorize
      ?response_type=code
      &client_id=<APP ID>
      &redirect_uri=.../auth/qq/callback
      &scope=get_user_info
      &state=...
  → 回调 /auth/qq/callback?code=...
  → GET https://graph.qq.com/oauth2.0/token?fmt=json
      grant_type=authorization_code&client_id=...&client_secret=...&code=...&redirect_uri=...
  → GET https://graph.qq.com/oauth2.0/me?fmt=json&unionid=1
      access_token=...
      → {openid, unionid?}
  → GET https://graph.qq.com/user/get_user_info?fmt=json
      access_token=...&oauth_consumer_key=<APP ID>&openid=...
  → uid = unionid（有就优先），回退 openid
```

与标准 OAuth 2.0 的差异，插件里都已处理：

- token 接口是 **GET**，要带 `fmt=json` 才是 JSON，否则返回 query string（插件两种都能解析）；
- `/oauth2.0/me` 默认返回 `callback( {...} );` 形式的 JSONP，插件会自动剥壳；
- 用户信息必须额外传 `oauth_consumer_key`（APP ID）和 `openid`。

## 账号与 UnionID

- 身份标识按 `unionid` → `openid` 的顺序取：
  - `unionid`：同一 QQ 互联开发者账号下的统一身份，多个应用可共用。需要在 QQ 互联申请
    「unionID 接口调用权限」，否则 `/oauth2.0/me` 会返回 `100048 companyid not set`。
  - `openid`：当前应用内的唯一标识。
- 插件会带 `unionid=1` 请求 `/oauth2.0/me`；如果应用没有该权限，会自动去掉该参数重试，
  登录不会失败，只是退回用 `openid`。
- 如果站点已有用 `openid` 登录的账号，之后申请到 unionID 权限并切换后，同一用户会被识别成
  `unionid` 的新账号，需要自行迁移（合并 `user_associated_accounts`）。

## 账号与邮箱

- QQ 互联不返回邮箱，用户首次登录会进入注册页填写并验证邮箱。
- 插件不把任何第三方资料当作已验证邮箱（`primary_email_verified?` 返回 `false`）。

## 常见问题

**登录按钮不显示？**
确认总开关已打开，且 APP ID / APP Key 都已填写。

**`redirect uri is illegal`？**
回调地址与 QQ 互联后台登记的不一致，或不在登记的主域名下。

**`code to access token error` / `error: 100019`？**
code 已过期或被重复使用（code 只能用一次，10 分钟有效），重新发起登录即可。

**`access token check failed` / `error: 100016`？**
access_token 失效，重新登录。

**没有昵称/头像？**
检查 `qq_login_scope` 是否包含 `get_user_info`，以及应用是否已通过审核。

**没有返回 unionid / `100048 companyid not set`？**
还没有 unionID 接口调用权限，插件会自动退回 `openid` 登录；到 QQ 互联申请权限后无需改代码。

**日志排查**
搜索 `[qq-login]`，插件会记录 token/openid/userinfo 请求失败的原因（含 QQ 的 `error`、`ret`）。

## 文档

- [使用 Authorization Code 获取 Access Token](https://wiki.connect.qq.com/使用authorization_code获取access_token)
- [get_user_info](https://wiki.connect.qq.com/get_user_info)
- [概念和术语（openid / unionid）](https://wiki.connect.qq.com/概念和术语)
- [视觉素材下载](https://wiki.connect.qq.com/%e8%a7%86%e8%a7%89%e7%b4%a0%e6%9d%90%e4%b8%8b%e8%bd%bd/)：插件图标（`03_qq_symbol.psd`）来源

## License

[Apache License 2.0](LICENSE)
