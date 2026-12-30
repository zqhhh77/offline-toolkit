#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)
version=1.31.11
name="nginx-${version}-kylin-v10-halberd-x86_64"
prefix=/usr/local/nginx
url="https://nginx.org/download/nginx-${version}.tar.gz"
# Nginx 官网发布的 Roman Arutyunyan 公钥；更新源码版本时重新核对签名者。
signer_fingerprint=43387825DDB1BB97EC36BA5D007C8D7C15D87369
geoip2_commit=cbaa35461c62a99d2577e6bae3273492502d8769
geoip2_url=https://github.com/leev/ngx_http_geoip2_module
out=${1:?缺少输出目录}
: "${BUILD_IMAGE:?缺少构建镜像标识}"
: "${BUILD_COMMIT:?缺少构建提交标识}"
[[ $(uname -m) == x86_64 ]] || { echo '仅支持 x86_64 构建' >&2; exit 1; }
# shellcheck disable=SC1091
source /etc/os-release
[[ $ID == rocky && ${VERSION_ID%%.*} == 8 ]] || { echo '构建需要 Rocky Linux 8' >&2; exit 1; }

mkdir -p -- "$out"
out=$(cd -- "$out" && pwd -P)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cd -- "$work"

dnf install -y --enablerepo=powertools --setopt=install_weak_deps=False \
    /usr/bin/curl gnupg2 gcc make binutils tar gzip openssl-devel pcre2-devel zlib-devel libxml2-devel libxslt-devel gd-devel
# 仅构建容器需要 patchelf；目标服务器无需安装。
dnf install -y epel-release
dnf install -y --setopt=install_weak_deps=False patchelf
dnf install -y --setopt=install_weak_deps=False git libmaxminddb-devel

download() {
    curl --fail --silent --show-error --location --retry 3 --proto '=https' --proto-redir '=https' \
        --output "$1" "$2"
}
download source.tar.gz "$url"
download source.tar.gz.asc "$url.asc"
download signer.key https://nginx.org/keys/arut.key

mkdir -m 0700 -- "$work/gnupg"
gpg_cmd=(gpg --batch --no-options --homedir "$work/gnupg" --no-auto-key-retrieve)
"${gpg_cmd[@]}" --import signer.key
"${gpg_cmd[@]}" --status-fd 1 --verify source.tar.gz.asc source.tar.gz > signature-status.txt
if ! awk -v pinned="$signer_fingerprint" '
    $1 == "[GNUPG:]" && $2 == "VALIDSIG" && $3 == pinned { verified = 1 }
    END { exit !verified }
' signature-status.txt; then
    echo 'Nginx 源码签名与固定的签名者指纹不匹配' >&2
    exit 1
fi
source_sha256=$(sha256sum source.tar.gz)
source_sha256=${source_sha256%% *}
echo "Nginx 源码签名验证通过：$signer_fingerprint"

git clone --quiet "$geoip2_url" ngx_http_geoip2_module
git -C ngx_http_geoip2_module checkout --quiet "$geoip2_commit"
[[ $(git -C ngx_http_geoip2_module rev-parse HEAD) == "$geoip2_commit" ]]
[[ -f ngx_http_geoip2_module/ngx_stream_geoip2_module.c ]]
export GEOIP2_ADDON_DIR="$work/ngx_http_geoip2_module"

tar -xzf source.tar.gz
cd -- "nginx-$version"
options=(
    --prefix="$prefix"
    --sbin-path=sbin/nginx --conf-path=conf/nginx.conf
    --error-log-path=logs/error.log --http-log-path=logs/access.log
    --pid-path=run/nginx.pid --lock-path=run/nginx.lock
    --http-client-body-temp-path=tmp/client_body --http-proxy-temp-path=tmp/proxy
    --http-fastcgi-temp-path=tmp/fastcgi --http-scgi-temp-path=tmp/scgi
    --http-uwsgi-temp-path=tmp/uwsgi
    --with-file-aio --with-http_ssl_module --with-http_v2_module
    --with-http_realip_module --with-http_addition_module
    --with-http_xslt_module --with-http_image_filter_module
    --with-http_sub_module --with-http_dav_module --with-http_flv_module
    --with-http_mp4_module --with-http_gunzip_module --with-http_gzip_static_module
    --with-http_random_index_module --with-http_secure_link_module --with-http_slice_module
    --with-http_auth_request_module --with-mail --with-mail_ssl_module
    --with-pcre-jit --with-stream --with-stream_ssl_module
    --with-stream_ssl_preread_module --with-debug
    --add-module="$work/ngx_http_geoip2_module"
    --add-module="$repo/configs/nginx/ngx_stream_geoip2_module"
    '--with-cc-opt=-O2 -g -pipe -Wall -D_FORTIFY_SOURCE=2 -fstack-protector-strong'
    '--with-ld-opt=-Wl,-z,relro -Wl,-z,now'
)
./configure "${options[@]}"
make -j"$(nproc)"
if compgen -G 'objs/*.so' >/dev/null; then
    echo '离线包只允许内置 Nginx 模块，不应生成模块 .so' >&2
    exit 1
fi
make install DESTDIR="$work/stage"

bundle="$work/$name"
mv -- "$work/stage$prefix" "$bundle"
mkdir -p -- "$bundle"/{lib,run,logs,tmp,licenses}
install -m 0644 "$repo/configs/nginx/nginx.conf" "$bundle/conf/nginx.conf"
install -m 0644 "$repo/docs/nginx-kylin-v10.md" "$bundle/README.md"
install -m 0644 "$work/ngx_http_geoip2_module/LICENSE" "$bundle/licenses/ngx_http_geoip2_module-LICENSE"
install -m 0644 LICENSE "$bundle/licenses/nginx-LICENSE"

# 保留目标系统的 glibc 和加载器；其余 ELF 依赖按 SONAME 携带。
nginx="$bundle/sbin/nginx"
ldd "$nginx" > "$bundle/BUILD-LINKS.txt"
if grep -Fq 'not found' "$bundle/BUILD-LINKS.txt"; then
    cat "$bundle/BUILD-LINKS.txt" >&2
    exit 1
fi
printf 'SONAME\tRPM\n' > "$bundle/BUNDLED-LIBS.tsv"
while read -r soname path; do
    case "$soname" in
        ld-linux*.so.*|libc.so.6|libm.so.6|libmvec.so.1|libpthread.so.0|libdl.so.2|librt.so.1|libresolv.so.2|libutil.so.1|libanl.so.1|libnss_*.so.2)
            continue ;;
    esac
    real_path=$(readlink -f -- "$path")
    rpm_name=$(rpm -qf --qf '%{NAME}' "$real_path")
    rpm_version=$(rpm -qf --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}' "$real_path")
    [[ $rpm_name != glibc ]] || { echo "未识别的 glibc 依赖: $soname" >&2; exit 1; }
    install -m 0644 -- "$real_path" "$bundle/lib/$soname"
    printf '%s\t%s\n' "$soname" "$rpm_version" >> "$bundle/BUNDLED-LIBS.tsv"
    if [[ ! -d $bundle/licenses/$rpm_name ]]; then
        mkdir -- "$bundle/licenses/$rpm_name"
        while IFS= read -r license; do
            [[ -f $license ]] || continue
            cp -L --parents -- "$license" "$bundle/licenses/$rpm_name/"
        done < <(rpm -qL "$rpm_name")
    fi
done < <(awk '$2 == "=>" && $3 ~ /^\// {print $1, $3}' "$bundle/BUILD-LINKS.txt" | sort -u)

# DT_RPATH 也用于间接依赖；运行库位于可执行文件的相邻 lib 目录。
patchelf --force-rpath --set-rpath '$ORIGIN/../lib' "$nginx"
[[ $(patchelf --print-rpath "$nginx") == '$ORIGIN/../lib' ]]

{
    printf 'target=Kylin Linux Advanced Server V10 (Halberd) x86_64\n'
    printf 'build_image=%s\ncommit=%s\nsource=%s\nsource_sha256=%s\nsource_signer_fingerprint=%s\n' \
        "$BUILD_IMAGE" "$BUILD_COMMIT" "$url" "$source_sha256" "$signer_fingerprint"
    printf 'geoip2_module_source=%s\ngeoip2_module_commit=%s\n' "$geoip2_url" "$geoip2_commit"
    printf 'configure:'
    printf ' %q' "${options[@]}"
    printf '\n\nRPM packages in build environment:\n'
    rpm -qa | sort
} > "$bundle/BUILD-INFO.txt"

tar -C "$work" --owner=0 --group=0 --numeric-owner -czf "$out/$name.tar.gz" "$name"
cd -- "$out"
sha256sum "$name.tar.gz" > "$name.tar.gz.sha256"
