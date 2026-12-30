# Nginx 1.31.11 离线部署：银河麒麟 V10（Halberd）x86_64

目标为银河麒麟高级服务器 V10（Halberd）`x86_64`。构建和断网测试使用 Rocky Linux 8 `x86_64`，不是麒麟镜像。**Rocky 通过不代表麒麟实机已验证。**

## 在 GitHub Actions 构建

1. 将项目推送到 GitHub 仓库，确保工作流文件已进入默认分支。
2. 在 **Actions → Build Nginx 1.31.11 for Kylin V10 (x86_64) → Run workflow** 选择 `main` 后运行，无需填写参数。CI 下载源码及其独立 PGP 签名，使用固定指纹的 Nginx 上游公钥验签；验签失败时不会解包或编译。
3. 工作流在 GitHub 托管 runner 下载、构建、打包，并在无外网的干净 Rocky 容器中检查内置模块配置和 HTTP 响应。测试通过后，在该次运行的 **Artifacts** 下载 `nginx-1.31.11-kylin-v10-halberd-x86_64`，从外层 ZIP 取出 `.tar.gz` 与 `.tar.gz.sha256`，一起传入离线服务器。保持 `.tar.gz` 原样，以保留可执行权限。

构建以 Rocky 8 标签解析出的镜像摘要运行，同次测试使用同一摘要；镜像标签及 RPM 仓库内容仍会更新。包内 `BUILD-INFO.txt` 记录实际镜像、源码哈希、构建参数、第三方模块提交和 RPM 版本，不承诺跨次构建逐字节一致。

## 在目标服务器解包运行

需要 Linux `x86_64`、Bash、`tar`、`sha256sum`，以及与 Rocky Linux 8 构建结果兼容的系统 glibc（构建基线 2.28）和 x86_64 ELF 加载器。其余采集到的 ELF 依赖（含 `libxslt.so.1`、`libmaxminddb.so.0` 等）放在 `lib/`，详见 `BUNDLED-LIBS.tsv`。**必须连同整个 `lib/` 一起部署，不能只复制 `sbin/nginx`。** 部署和运行不需要在线软件源。

默认部署目录为 `/usr/local/nginx`，压缩包文件名仍包含版本和目标架构。在两个产物文件所在目录，以管理员身份执行以下命令；将 `nginxsvc` 替换为服务器上已有的非 root 服务账号。目标目录已存在时会停止，不覆盖旧文件。

```bash
pkg=nginx-1.31.11-kylin-v10-halberd-x86_64
dest=/usr/local/nginx
service_user=nginxsvc

test "$(id -u "$service_user")" -gt 0 &&
    sha256sum -c "$pkg.tar.gz.sha256" &&
    mkdir -m 0755 -- "$dest" &&
    tar --no-same-owner -xzf "$pkg.tar.gz" -C "$dest" --strip-components=1 &&
    chown -R -- "$service_user" "$dest/logs" "$dest/run" "$dest/tmp" &&
    runuser -u "$service_user" -- "$dest/sbin/nginx" -V &&
    runuser -u "$service_user" -- "$dest/sbin/nginx" -t &&
    runuser -u "$service_user" -- "$dest/sbin/nginx" &&
    curl --noproxy '*' -fsS http://127.0.0.1:8080/healthz
```

`/usr/local/nginx` 是编译时的默认前缀，在该目录部署无需传 `-p`。解包到其他目录时，在解包后的目录内以普通用户运行 `./sbin/nginx -p "$PWD/" -t` 和 `./sbin/nginx -p "$PWD/"`，重载及停止也须使用相同的 `-p`。配置由管理员维护时，重载和停止仍使用启动服务的账号。

健康检查应返回 `offline-nginx-ok`。`curl` 仅用于测试，不是服务依赖。校验或配置检查失败时，不要继续启动；遇到 `GLIBC_* not found` 或 `cannot open shared object file`，请检查 `lib/` 是否与 `sbin/nginx` 一起部署，并记录完整错误及 `getconf GNU_LIBC_VERSION` 输出，不要替换麒麟系统的 glibc。

- `sbin/nginx` 就是原生二进制，会自动从包内 `lib/` 查找随包分发的动态库，无需启动脚本或设置 `LD_LIBRARY_PATH`。
- 配置在 `conf/nginx.conf`，默认只监听 `127.0.0.1:8080`；按需修改端口和监听地址，部署证书、代理地址等由实际环境决定。
- 在默认部署目录内，重载：`./sbin/nginx -t && ./sbin/nginx -s reload`。停止：`./sbin/nginx -s quit`。该包不注册 systemd 服务。
- 卸载：确认进程已经退出后，备份自定义配置、日志和站点数据，再删除解压目录。不覆盖 `/etc/nginx` 或 `/usr/sbin/nginx`。

## 与参考构建参数的差异

采用独立目录布局和 PCRE2，IPv6 无需旧的 `--with-ipv6` 开关。当前构建选用的模块都直接编进 `sbin/nginx`，包括 XSLT、图像滤镜、Mail、Stream、Stream SSL、SSL Preread，以及 HTTP/Stream 两个 GeoIP2 模块。包内不提供独立的 Nginx 模块 `.so`，但仍需保留 `lib/` 下的运行库。

在配置顶层写 `stream {}`（与 `http {}` 并列），在对应的 `stream` → `server` 中设置 `ssl_preread on;`，即可读取 TLS ClientHello 的 `$ssl_preread_protocol` 等变量，无需终止 TLS。

GeoIP2 使用第三方模块 `leev/ngx_http_geoip2_module`（固定提交 `cbaa35461c62a99d2577e6bae3273492502d8769`）。`ngx_http_geoip2_module` 和 `ngx_stream_geoip2_module` 均通过 `--add-module` 静态编译进二进制，无需 `load_module`。Nginx 官方 `configure` 没有 `--with-http_geoip2_module` 选项。模块运行需要 MaxMind `.mmdb` 数据库文件；**离线包不含数据库**，请从 MaxMind 获取需要的数据库并离线复制到服务器，例如：

```nginx
http {
    geoip2 /usr/local/nginx/conf/GeoLite2-Country.mmdb {
        $geoip2_data_country_code country iso_code;
    }
}

stream {
    geoip2 /usr/local/nginx/conf/GeoLite2-Country.mmdb {
        $geoip2_data_country_code country iso_code;
    }
}
```

从旧包迁移时，请删除这些已内置模块对应的 `load_module` 行（包括配置引用的其他文件中的行），再运行 `nginx -t`。未选用的模块不在包内，例如 Perl、Google perftools 和 HTTP degradation。
