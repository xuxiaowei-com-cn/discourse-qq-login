# Discourse QQ 登录插件

这个插件允许用户使用 QQ（QQ 互联）登录 Discourse：

- **网页扫码登录**：网站应用 OAuth 2.0，入口 `/auth/qq`；
- **APP 内登录**：安卓 / 鸿蒙 / iOS App 用 QQ SDK 授权，插件校验后给已绑定的论坛用户签发 User API Key；
- **三个平台开关**：安卓、鸿蒙、iOS 可以分别启用或关闭，互不影响。

## 功能概览

| 渠道 | App 端拿到 | 服务端校验 | QQ 互联应用类型 |
|---|---|---|---|
| 网页扫码 | `code`（浏览器回调） | 网站应用 APP ID / APP Key 换 token | 网站应用 |
| 安卓 APP | `access_token` + `openid` | `/oauth2.0/me` + 校验 `client_id` | 移动应用（三个平台共用） |
| iOS APP | `access_token` + `openid` | `/oauth2.0/me` + 校验 `client_id` | 移动应用（三个平台共用） |
| 鸿蒙 APP | `authCode` | 移动应用 APP ID / APP Key 换 token，再校验 | 移动应用（三个平台共用） |

- 身份标识：优先 `unionid`，没有 unionID 权限时回退 `openid`；
- 用户资料：网页登录会取昵称、头像；QQ 互联不返回邮箱；
- APP 内登录默认**只对已经绑定 QQ 的论坛用户生效**；开启 `qq_login_registration_enabled` 后，未绑定用户可在 App 内注册（邮箱确认 + 手机号短信），不按邮箱自动关联。

## 一、网页扫码登录

### 登录入口与回调

- 登录入口：`/auth/qq`
- 回调地址：`https://你的论坛域名/auth/qq/callback`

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

### 5. 登录流程

```text
点击「QQ登录」
  → https://graph.qq.com/oauth2.0/authorize
      ?response_type=code
      &client_id=<网站应用 APP ID>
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
      access_token=...&oauth_consumer_key=<网站应用 APP ID>&openid=...
  → uid = unionid（有就优先），回退 openid
```

与标准 OAuth 2.0 的差异，插件里都已处理：

- token 接口是 **GET**，要带 `fmt=json` 才是 JSON，否则返回 query string（插件两种都能解析）；
- `/oauth2.0/me` 默认返回 `callback( {...} );` 形式的 JSONP，插件会自动剥壳；
- 用户信息必须额外传 `oauth_consumer_key`（APP ID）和 `openid`。

## 二、APP 内登录

0.3.0 新增 APP 内登录，0.4.0 新增未绑定注册。App 不打开浏览器，而是用 QQ SDK 拉起授权。插件提供四个接口：

| 方法 | 路径 | 作用 |
|---|---|---|
| `GET` | `/qq-login/status` | 查询插件状态与各平台是否可用 |
| `POST` | `/qq-login/challenge` | 获取一次性 `nonce`（5 分钟有效） |
| `POST` | `/qq-login/user-api-key` | 用 QQ 凭证换 User API Key |
| `POST` | `/qq-login/register` | 未绑定且注册开启时，用 `registration_ticket` 建号并绑定 QQ |

### 前提：先在论坛绑定 QQ

APP 内登录默认只认 `user_associated_accounts` 里 `provider_name = "qq"` 的关联：

1. 用户在论坛网页点「QQ登录」完成扫码登录，或登录后在「偏好设置 → 关联账号」绑定 QQ；
2. 绑定关系写入 `provider_uid = unionid`（没有 unionID 权限时是网站应用的 openid）；
3. App 内再调用上面的接口，插件按同一身份找到论坛用户并签发 API Key。

未绑定时返回 `409 {"error":"qq_login.not_linked"}`。插件开启 `qq_login_registration_enabled` 且
discourse-sms 的 App 注册手机号验证可用时，响应会带 `registration_ticket` / `registration_fields`，
App 转到注册页完成建号；否则引导用户先到网页完成登录 / 绑定。

> **强烈建议申请 unionID 权限**：同一个 QQ 用户在网站应用、安卓应用、iOS 应用、鸿蒙应用里的
> `openid` 各不相同，只有 `unionid` 相同。没有 unionID 权限时，网页绑定的身份是网站应用的
> openid，App 拿到的是移动应用的 openid，两者对不上，APP 内登录会一直返回 `not_linked`。

### 平台与凭证

APP 内登录的安卓 / 鸿蒙 / iOS **共用一套** QQ 互联移动应用凭证：

| 设置 | 说明 |
|---|---|
| `qq_login_app_client_id` | 移动应用 APP ID，三个平台共用 |
| `qq_login_app_client_secret` | 移动应用 APP Key；鸿蒙必填，安卓 / iOS 传 `access_token` 时可不填 |
| `qq_login_registration_enabled` | 未绑定用户是否允许在 App 内注册（默认关闭；需要 discourse-sms 的 `sms_require_phone_on_app_signup`） |

三个开关只控制对应平台是否允许走 APP 内登录：

| 平台 | 开关 |
|---|---|
| 安卓 | `qq_login_android_enabled` |
| 鸿蒙 | `qq_login_harmony_enabled` |
| iOS | `qq_login_ios_enabled` |

- 三个开关互相独立，但都受总开关 `qq_login_enabled` 控制；
- 网页扫码登录仍然使用 `qq_login_client_id` / `qq_login_client_secret`（网站应用），
  与 APP 内登录凭证互不影响；
- 只配置 APP 内登录凭证、不配置网站应用时，网页登录按钮不会出现，APP 内登录仍可单独使用。

### 3.1 查询状态

```http
GET /qq-login/status?platform=android
```

即使平台未开启也返回 `200`，App 可据此区分「装了插件但没开」与「没装插件」：

```json
{
  "plugin": "discourse-qq-login",
  "version": "0.4.0",
  "enabled": true,
  "native": true,
  "web": true,
  "bound_only": false,
  "registration": true,
  "app_id": "101234567",
  "platforms": {
    "android": { "enabled": true, "app_id": "101234567" },
    "harmony": { "enabled": false, "app_id": "" },
    "ios": { "enabled": false, "app_id": "" }
  }
}
```

- `native`：任意一个平台的 APP 内登录可用时为 `true`；
- `platforms[<平台>].enabled`：该平台是否可用（总开关 + 平台开关 + APP 内登录 APP ID，
  鸿蒙还需要 APP Key）；
- `app_id`：只有请求带 `?platform=...` 且该平台可用时才返回 APP 内登录 APP ID，
  否则为空字符串；**不会返回 APP Key**；
- `registration`：未绑定用户是否可以在 App 内注册；`bound_only` 是它的取反；
- `web`：网页扫码登录是否可用，供 App 在 `not_linked` 时决定是否引导用户去网页绑定。

### 3.2 获取 nonce

```http
POST /qq-login/challenge
→ {"nonce":"<64 位十六进制>","expires_in":300}
```

- `nonce` 存在服务端缓存中，5 分钟有效，**只能使用一次**；
- 每个 IP 每分钟最多 30 次；超出返回 `429 {"error":"qq_login.rate_limited"}`；
- 没有任何平台的 APP 内登录可用时返回 `404 {"error":"qq_login.disabled"}`。

### 3.3 换取 User API Key

请求使用 `application/x-www-form-urlencoded`：

| 字段 | 必填 | 说明 |
|---|---|---|
| `platform` | 是 | `android` / `harmony` / `ios` |
| `nonce` | 是 | 上一步 `challenge` 返回的 64 位十六进制字符串 |
| `code` | 鸿蒙必填 | 鸿蒙 QQ SDK 返回的一次性 `authCode`；安卓 / iOS 只有改用服务端换 token 时才需要 |
| `access_token` | 安卓 / iOS 必填 | QQ SDK 返回的 `access_token`；与 `code` 二选一 |
| `openid` | 否 | QQ SDK 返回的 `openid`；传了会与服务端 `/oauth2.0/me` 的结果比对 |
| `public_key` | 是 | App 生成的 RSA 公钥 PEM（至少 2048 位） |
| `padding` | 否 | `oaep` 或空（空表示 PKCS#1 v1.5） |
| `client_id` | 是 | App 安装级标识，最长 64 字符 |
| `application_name` | 否 | 显示在论坛「已授权的应用」中的名称，留空时默认「论坛坞」 |
| `scopes` | 是 | 逗号分隔，必须在站点 `allow_user_api_key_scopes` 白名单内 |
| `push_url` | 否 | 推送地址；不传则 payload 中 `push=false` |

成功：

```json
{"payload":"<Base64(RSA 加密的 {key,nonce,push,api})>"}
```

App 用自己的私钥解密（与 `padding` 对应），得到：

```json
{"key":"...","nonce":"<请求中的 nonce>","push":false,"api":4}
```

失败统一返回 `{"error":"qq_login.<reason>"}`，HTTP 状态码见下表。

#### App 端取凭证的差异

- **安卓**：`Tencent.login(...)` 的 `onComplete(JSONObject)` 里有 `access_token`、`openid`；
- **iOS**：`TencentOAuth` 登录成功后取 `accessToken`、`openId`；
- **鸿蒙**：`IQQOpenApi.login(...)` 返回 `authCode`，把 `authCode` 作为 `code` 提交，
  由插件用共用的移动应用 APP ID / APP Key 换 `access_token`。

### 3.4 错误码

| HTTP | error | 含义 |
|---|---|---|
| 404 | `qq_login.disabled` | 没有任何平台的 APP 内登录可用 |
| 404 | `qq_login.platform_disabled` | 指定平台未开启或凭证不完整 |
| 429 | `qq_login.rate_limited` | challenge 或 create 接口触发限流 |
| 422 | `qq_login.invalid_platform` | `platform` 不是 `android` / `harmony` / `ios` |
| 422 | `qq_login.nonce_mismatch` | nonce 格式错误 / 不存在 / 已消费 |
| 422 | `qq_login.code_missing` | 既没有 `code` 也没有 `access_token` |
| 422 | `qq_login.token_missing` | 安卓 / iOS 没有传 `access_token` |
| 422 | `qq_login.secret_missing` | 上送 `code` 但 APP 内登录没有配置 APP Key |
| 401 | `qq_login.invalid_code` | QQ 拒绝该 `code`（过期、已使用、APP Key 不匹配等） |
| 401 | `qq_login.invalid_token` | `access_token` 无效、过期，或 token 不属于本平台应用 |
| 502 | `qq_login.connection_error` | 请求 QQ 接口网络失败 |
| 409 | `qq_login.token_replayed` | 同一个 `code` 已经使用过（`access_token` 可重复使用，不参与重放缓存） |
| 404 | `qq_login.registration_disabled` | 注册开关未开，或 discourse-sms 的 App 注册手机号验证不可用 |
| 422 | `qq_login.registration_expired` | `registration_ticket` 已过期 / 已使用 |
| 422 | `qq_login.email_required` / `email_invalid` / `email_taken` | 注册邮箱缺失 / 无效 / 已被占用 |
| 422 | `qq_login.username_required` / `username_taken` / `username_invalid` | 用户名缺失 / 被占用 / 不合法 |
| 409 | `qq_login.already_linked` | 该 QQ 身份在注册过程中已绑定其他论坛账号 |
| 422 | `qq_login.phone_invalid` / `phone_taken` / `sms_token_invalid` / `sms_unavailable` | 手机号或 discourse-sms 注册 token 校验失败 |
| 422 | `qq_login.user_field_required` / `user_field_invalid` | 论坛注册 UserField（含条款确认）未填 / 不合法 |
| 403 | `qq_login.invite_only` / `discourse_connect` | 论坛仅邀请注册 / 使用 Discourse Connect |
| 409 | `qq_login.not_linked` | QQ 身份没有绑定论坛用户 |
| 403 | `qq_login.suspended` | 论坛账号已停用 |
| 403 | `qq_login.pending_approval` | 论坛账号未激活或待审核 |
| 403 | `qq_login.second_factor_required` | 论坛账号开启了 2FA，APP 一键登录不绕过 |
| 422 | `qq_login.scopes_missing` | `scopes` 为空 |
| 422 | `qq_login.scopes_not_allowed` | 请求了白名单外的 scope |
| 422 | `qq_login.public_key_invalid` | 公钥不是合法 RSA 或不足 2048 位 |
| 422 | `qq_login.client_id_invalid` | `client_id` 为空或超过 64 字符 |
| 422 | `qq_login.encrypt_failed` | RSA 加密失败 |
| 500 | `qq_login.internal` | 未预期的服务端错误 |

补充规则：

- `access_token` 校验时必须通过 `/oauth2.0/me` 返回的 `client_id` 等于该平台配置的
  APP ID，防止拿其他 QQ 应用的 token 登录；
- 每次 `create` 每个 IP 每 10 分钟最多 20 次；同一个 QQ 身份每 10 分钟最多 10 次；
- `nonce` 无论成功失败都只消费一次；只有鸿蒙的 `code` 验证通过后按哈希做 10 分钟重放缓存，
  Android / iOS 的 `access_token` 是可重复使用的 bearer token，不做重放拒绝
  （否则同一 QQ 账号在手机 / 模拟器 / 重装后会互相顶掉）；
- 开启了 2FA 的账号直接拒绝，避免绕过二次验证。

### 3.5 APP 内登录流程图

```mermaid
sequenceDiagram
  autonumber
  participant U as 用户
  participant App as 论坛坞 App
  participant D as Discourse 论坛
  participant P as discourse-qq-login
  participant Q as QQ 互联

  Note over U,D: 前提：先在论坛绑定 QQ
  U->>D: 网页扫码登录 / 关联账号
  D->>Q: OAuth 授权
  Q-->>D: unionid / openid
  D->>D: 写入 user_associated_accounts<br/>(provider_name = qq)

  Note over U,App: 绑定完成后才能 APP 内登录
  U->>App: 点击「QQ 登录」
  App->>P: GET /qq-login/status?platform=android
  P-->>App: native=true, app_id
  App->>P: POST /qq-login/challenge
  P-->>App: nonce
  App->>Q: QQ SDK 拉起授权
  Q-->>App: access_token + openid（鸿蒙为 authCode）
  App->>P: POST /qq-login/user-api-key<br/>(platform + 凭证 + nonce + RSA 公钥)
  P->>Q: /oauth2.0/me 校验 token<br/>（鸿蒙先换 token）
  P->>P: 校验 client_id / unionid / nonce / 重放
  P->>D: 按 unionid（或 openid）查已绑定用户

  alt 已绑定
    P->>D: 创建 UserApiKey
    P-->>App: RSA 加密的 {key, nonce, push, api}
    App->>App: 私钥解密并保存账号
  else 未绑定
    P-->>App: qq_login.not_linked
    App->>U: 提示先走网页登录 / 绑定
  end
```

## 设置

后台 → 插件 → QQ 登录 → 设置（或 后台 → 设置 → 登录与认证）：

| 设置 | 说明 |
|---|---|
| `qq_login_enabled` | 总开关；关闭后网页按钮和 APP 接口都不可用 |
| `qq_login_client_id` | 网站应用 APP ID（扫码登录） |
| `qq_login_client_secret` | 网站应用 APP Key（扫码登录） |
| `qq_login_scope` | 网页授权 scope，多个用逗号分隔，默认 `get_user_info` |
| `qq_login_app_client_id` | APP 内登录移动应用 APP ID（三个平台共用） |
| `qq_login_app_client_secret` | APP 内登录移动应用 APP Key（鸿蒙必填） |
| `qq_login_android_enabled` | 启用安卓 APP 内登录 |
| `qq_login_harmony_enabled` | 启用鸿蒙 APP 内登录 |
| `qq_login_ios_enabled` | 启用 iOS APP 内登录 |
| `qq_login_button_title` | 网页登录按钮文字，默认「QQ登录」 |

- 网页按钮：`qq_login_enabled` 打开，且 `qq_login_client_id` / `qq_login_client_secret` 都填写；
- APP 内登录：`qq_login_enabled` + 对应平台开关 + `qq_login_app_client_id`；鸿蒙还需要 `qq_login_app_client_secret`。

## 部署（Docker Compose）

本仓库的插件目录可以直接挂载到官方镜像：

```yaml
volumes:
  - ../../../cnb.cool/xuxiaowei.com.cn/discourse-submodule/discourse-qq-login:/var/www/discourse/plugins/discourse-qq-login
```

重启 web 容器后，插件随 Discourse 一起加载：

```shell
docker compose up -d web
docker compose logs -f web | grep -i qq-login
```

验证接口（未配置凭证时应返回 `200` + `native=false`）：

```shell
curl -s 'http://127.0.0.1/qq-login/status?platform=android'
```

## 常见问题

**网页登录按钮不显示？**
确认总开关已打开，且网站应用的 APP ID / APP Key 都已填写。只配置移动应用时网页按钮不会出现。

**`redirect uri is illegal`？**
回调地址与 QQ 互联后台登记的不一致，或不在登记的主域名下。

**`code to access token error` / `error: 100019`？**
code 已过期或被重复使用（code 只能用一次，10 分钟有效），重新发起登录即可。

**`access token check failed` / `error: 100016`？**
access_token 失效，重新登录。

**没有昵称/头像？**
检查 `qq_login_scope` 是否包含 `get_user_info`，以及网站应用是否已通过审核。

**没有返回 unionid / `100048 companyid not set`？**
还没有 unionID 接口调用权限，网页登录会自动退回 `openid`；APP 内登录仍会尝试用
openid 匹配，但移动应用与网站应用的 openid 不同，通常匹配不到，建议到 QQ 互联申请权限。

**APP 内登录返回 `qq_login.platform_disabled`？**
对应平台开关没开，或 APP 内登录 APP ID 没填；鸿蒙还需要 APP Key。

**APP 内登录返回 `qq_login.invalid_token`？**
`access_token` 已过期、被其他应用使用，或 `client_id` 与 APP 内登录 APP ID 对不上。
三个平台共用一套 APP ID，请检查 `qq_login_app_client_id` 是否填的是该移动应用的 APP ID。

**APP 内登录返回 `qq_login.invalid_code`？**
鸿蒙 `authCode` 已过期或被重复使用（短期且一次有效），或 APP 内登录 APP ID / APP Key
与 QQ 互联后台不一致。重新拉起授权即可。

**APP 内登录返回 `qq_login.not_linked`？**
该 QQ 身份还没有绑定论坛账号。先在论坛网页扫码登录，或在「偏好设置 → 关联账号」绑定
QQ，再回 App 重试。若日志显示没有 unionid，请先申请 unionID 权限。

**APP 内登录返回 `qq_login.second_factor_required`？**
论坛账号开启了 2FA。APP 一键登录不绕过二次验证，请先在网页完成 2FA 或关闭该账号的 2FA。

**日志排查**
搜索 `[qq-login]`，插件会记录 token / openid / client_id 校验失败的原因（不会记录
access_token、code 或 APP Key）。

## 文档

- [使用 Authorization Code 获取 Access Token](https://wiki.connect.qq.com/使用authorization_code获取access_token)
- [使用 Implicit Grant 获取 Access Token（移动端）](https://wiki.connect.qq.com/使用implicit_grant方式获取access_token)
- [获取用户 OpenID](https://wiki.connect.qq.com/获取用户openid_oauth2-0)
- [get_user_info](https://wiki.connect.qq.com/get_user_info)
- [概念和术语（openid / unionid）](https://wiki.connect.qq.com/概念和术语)
- [UnionID 介绍](https://wiki.connect.qq.com/unionid介绍)
- [HarmonyOS SDK 环境搭建](https://wiki.connect.qq.com/harmonyos_sdk环境搭建)
- [iOS SDK 接入指南](https://wiki.connect.qq.com/qq互联-ios-sdk-接入指南)
- [视觉素材下载](https://wiki.connect.qq.com/%e8%a7%86%e8%a7%89%e7%b4%a0%e6%9d%90%e4%b8%8b%e8%bd%bd/)：插件图标（`03_qq_symbol.psd`）来源

## License

[Apache License 2.0](LICENSE)
