#!/usr/bin/env bash
# 在 Ubuntu 24.04 上安装 XFCE 桌面 + xrdp + Fcitx5 中文拼音输入法 + Firefox。在目标服务器上执行：
#   sudo bash setup-xrdp.sh      （参数和退出码见 --help）
#
# xrdp 只监听本机的 127.0.0.1:3389，由另外建立的 SSH 隧道（单跳、多跳都可以）连过来。
# 可以重复执行；中途失败或中断后，重新执行即可接着完成。

set -Eeuo pipefail
trap 'echo "[错误] 第 $LINENO 行执行失败：$BASH_COMMAND" >&2' ERR
export LC_ALL=C.UTF-8   # 后面要解析一些命令的输出，固定用英文
umask 022               # xrdp 以普通用户运行，要能读到新写的配置文件

DESKTOP_USER=""
INSTALL_BROWSER=1
INI=/etc/xrdp/xrdp.ini
SESMAN_INI=/etc/xrdp/sesman.ini
# 本脚本管理的设置，每行一项：文件 段 键 值
SETTINGS="$INI Globals port tcp://127.0.0.1:3389
$SESMAN_INI Globals ListenAddress 127.0.0.1
$SESMAN_INI Security AllowRootLogin false"
PKGS=(xfce4 xfce4-terminal xrdp xorgxrdp dbus-x11 fonts-noto-cjk python3)   # python3 用于自检，云主机镜像通常自带
IM_PKGS=(im-config fcitx5 fcitx5-pinyin fcitx5-frontend-all fcitx5-config-qt fonts-noto-color-emoji)   # 拼音的候选词里有表情符号
TODO=()   # 需要用户处理的事项；不为空时退出码是 3

log()  { printf '\n==> %s\n' "$*"; }
warn() { printf '[警告] %s\n' "$*" >&2; }
die()  { printf '[错误] %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
用法：sudo bash setup-xrdp.sh [--user 用户名] [--no-browser]
  --user 用户名  登录远程桌面的用户；默认是执行 sudo 的用户，不存在则自动创建
                 （只是为这个用户准备好桌面，不会限制其他有密码的系统用户登录）
  --no-browser   不安装 Firefox 浏览器（它是 snap 包，连同依赖约 1.5 GB）
  --tunnel       可以省略：现在只有「只监听本机，通过 SSH 隧道连接」这一种方式
退出码：0 全部就绪；3 远程桌面服务已启动，但还有事要处理（例如账号没有密码、Firefox 没有装上、没能检查 RDP 应答）；其他值为失败
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --public) die "--public（公网直连）已经取消，本次没有做任何改动。
请去掉 --public 重新执行：xrdp 会改成只监听本机，通过 SSH 隧道连接。以前用公网模式装好的服务器，在那之前仍然对外开放" ;;
    --tunnel) ;;
    --user)   [[ $# -ge 2 ]] || die "--user 后面需要跟用户名"; DESKTOP_USER="$2"; shift ;;
    --user=*) DESKTOP_USER="${1#*=}" ;;
    --no-browser) INSTALL_BROWSER=0 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "未知参数：$1" ;;
  esac
  shift
done

# ---------- 读写配置文件 ----------
# 按 xrdp 自己的解析规则处理：段名和键名不分大小写，等号两边可以有空格，# 和 ; 之后是注释，
# 同名的段只认第一个，重复的键以最后一个为准。
ini_get() {   # ini_get 文件 段 键 [all]：加上 all 时输出重复的键的全部取值，每行一个
  awk -v s="$2" -v k="$3" -v all="${4:-}" '
    { sub(/[#;].*/, "") }
    match($0, /\[[^][]*\]/) {
      if (found) exit
      found = (tolower(substr($0, RSTART + 1, RLENGTH - 2)) == tolower(s))
      next
    }
    found && (i = index($0, "=")) {
      key = substr($0, 1, i - 1); val = substr($0, i + 1)
      gsub(/^[ \t]+|[ \t\r]+$/, "", key); gsub(/^[ \t]+|[ \t\r]+$/, "", val)
      if (tolower(key) == tolower(k)) { v = val; if (all) print val }
    }
    END { if (!all) print v }' "$1" 2>/dev/null || true
}

ini_set() {   # ini_set 段 键 值 <旧内容 >新内容：原位替换，去掉重复的键；没有这个键就补在段末尾
  awk -v s="$1" -v k="$2" -v v="$3" '
    function put() { if (found && !done) { print k "=" v; done = 1 } }
    { line = $0; sub(/[#;].*/, "", line) }
    match(line, /\[[^][]*\]/) {
      put()
      found = (!seen && tolower(substr(line, RSTART + 1, RLENGTH - 2)) == tolower(s))
      if (found) seen = 1
      print; next
    }
    found && (i = index(line, "=")) {
      key = substr(line, 1, i - 1); gsub(/^[ \t]+|[ \t]+$/, "", key)
      if (tolower(key) == tolower(k)) { put(); next }
    }
    { print }
    END { if (!seen) print "\n[" s "]"; if (!done) print k "=" v }'
}

# 文件写全了没有：启动桌面会话要用的设置都在，取值也没有只写一半
XORG_LINES=" lib=libxup.so param=/usr/lib/xorg/Xorg param=-config param=xrdp/xorg.conf param=-noreset param=-nolisten param=tcp param=-logfile param=.xorgxrdp.%s.log [Xvnc] "
ini_usable() {
  local cut params
  { [[ -f "$1" ]] && grep -qi '^[[:space:]]*\[globals\]' "$1" && grep -qiE '^[[:space:]]*(lib|param)[[:space:]]*=' "$1"; } || return 1
  if [[ -n "$(tail -c1 "$1")" ]]; then   # 最后一行没有换行符，可能断在了中间：
    # 它只是默认配置里 XORG_LINES 某一行的前一部分（真有这个 Xorg 配置文件的除外，那是管理员自己指定的）；
    cut="$(tail -n1 "$1")"
    [[ "$XORG_LINES" != *" $cut"* || "$XORG_LINES" == *" $cut "* || -f "/etc/X11/${cut#param=}" ]] || return 1
    # 或者整个文件只是 .new 的前一部分：旧版脚本先写好 .new，再用 cat 写回来，磁盘满了就会这样
    [[ "$(cmp "$1" "$1.new" 2>&1 || true)" != "cmp: EOF on $1 "* ]] || return 1
  fi
  # xrdp.ini 的 [Xorg] 段最后一项是会话类型 code，只有 0、10、20 三种
  [[ -z "$(ini_get "$1" Xorg lib)" || "$(ini_get "$1" Xorg code)" =~ ^(0|10|20)$ ]] || return 1
  # sesman.ini 的 [Xorg] 段（只用 Xvnc 的话可以没有）要有 -config 和它的取值，也不能停在还缺取值的参数上
  params=" $(ini_get "$1" Xorg param all | paste -sd' ') "
  [[ "$params" == "  " ]] || [[ "$params" == *" -config "[!\ ]* && "$params" != *" -"@(nolisten|logfile)" " ]]
}

config_problem() {   # config_problem 文件 [按哪个文件的要求检查]：不符合要求的设置，都符合时不输出
  local file section key value now
  ini_usable "$1" || { printf ' %s 内容不完整' "$1"; return; }
  while read -r file section key value; do
    [[ $file == "${2:-$1}" ]] || continue
    now="$(ini_get "$1" "$section" "$key")"
    # AllowRootLogin 写成 False、no、off、0 也是禁止，不用改
    [[ "$now" == "$value" || "$value ${now,,}" =~ ^false\ (false|no|off|0)$ ]] || printf ' %s=%s' "$key" "${now:-（没有设置）}"
  done <<<"$SETTINGS"
}

# 用写好的 $1.tmp 替换 $1。先落盘再改名：任何时候中断，$1 要么是旧内容，要么是完整的新内容
replace_file() { sync "$1.tmp" && mv -fT "$1.tmp" "$1" && sync "${1%/*}"; }
copy_file() { cp -aL "$1" "$2.tmp" && replace_file "$2"; }

# 配置文件残缺或丢失时，换回完整的内容。旧版脚本写入失败时，完整的新内容还留在 .new 里
restore_config() {
  local f="$1" src
  if [[ -s $f ]]; then copy_file "$f" "$f.damaged"; warn "$f 现有的内容另存为 $f.damaged"; fi
  for src in "$f.new" "$f.setup-xrdp.bak" "$f.bak" "$f.orig"; do
    if ini_usable "$src"; then
      warn "$f 内容不完整，用 $src 恢复"
      copy_file "$src" "$f"
      return
    fi
  done
  warn "$f 内容不完整，也没有可用的备份，换回 xrdp 软件包的默认配置"
  need_mask
  rm -f "$f"
  { apt_update && "${APT[@]}" -o Dpkg::Options::=--force-confmiss install --reinstall xrdp && ini_usable "$f"; } \
    || die "恢复 $f 失败，原因见上面 apt 的输出"
}

# 把两份配置改成要求的样子，已经符合的不动。先把两份新内容都写好并检查过，再逐个改名替换：
# 磁盘写满等问题在替换之前就会发现，那时两份原文件都没有动
configure() {
  local f text file section key value
  for f in "$INI" "$SESMAN_INI"; do
    rm -f "$f.tmp"
    [[ -n "$(config_problem "$f")" ]] || continue
    ini_usable "$f" || restore_config "$f"
    [[ -e $f.orig ]] || copy_file "$f" "$f.orig"   # 第一次改动前的版本，之后不再覆盖
    copy_file "$f" "$f.setup-xrdp.bak"             # 最近一次改动前的版本。不叫 .bak：那可能是管理员自己的备份
    text="$(<"$f")"
    while read -r file section key value; do
      if [[ $file == "$f" ]]; then text="$(ini_set "$section" "$key" "$value" <<<"$text")"; fi
    done <<<"$SETTINGS"
    cp -aL "$f" "$f.tmp"                           # 沿用原来的属主和权限
    { printf '%s\n' "$text" >"$f.tmp" && [[ -z "$(config_problem "$f.tmp" "$f")" && -w $f ]]; } \
      || die "写不了 $f 的新内容（磁盘已满或文件不可写），原来的配置没有改动"
  done
  for f in "$INI" "$SESMAN_INI"; do
    if [[ -e $f.tmp ]]; then replace_file "$f"; fi
  done
}

# ---------- 检查运行状态 ----------
installed() {
  # shellcheck disable=SC2016  # ${…} 是 dpkg-query 的格式，不需要 shell 展开
  [[ "$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null || true)" == installed ]]
}
missing() { local pkg; for pkg in "$@"; do installed "$pkg" || echo "$pkg"; done; }

LOOPBACK='^(127\.[0-9.]+|\[::1\]|\[::ffff:127\.[0-9.]+\]):'
# 进程 $1 正在监听的全部 TCP 地址和端口，用空格隔开。按进程查而不是按端口查，别的端口上的监听也能发现
listening() { ss -Htlnp | awk -v p="(\"$1\"," 'index($0, p) {print $4}' | paste -sd' '; }
# xrdp 和 xrdp-sesman 正在对外监听的地址，没有时不输出
exposed() { echo "$(listening xrdp) $(listening xrdp-sesman)" | tr ' ' '\n' | grep -vE "$LOOPBACK|^$" | paste -sd' ' || true; }
sesman_port() { local p; p="$(ini_get "$SESMAN_INI" Globals ListenPort)"; echo "${p:-3350}"; }
# 正在运行的远程桌面会话（断开了但没注销的也算），每行一个
sessions() {
  ps -ww -eo user:32=,pid=,etime=,args= | awk '
    /Xorg :[0-9]+ .*xrdp/ || /Xvnc :[0-9]+ .*\/sesman_/ {
      for (i = 4; i < NF && $i !~ /^:[0-9]+$/; i++);
      printf "  用户 %s，显示 %s，PID %s，已运行 %s\n", $1, $i, $2, $3
    }'
}

# 正在运行的 xrdp 有哪里不符合要求，都符合时不输出
runtime_problem() {
  local unit now
  for unit in xrdp xrdp-sesman; do
    systemctl is-active --quiet "$unit" || { echo "$unit 没有运行"; return; }
  done
  now="$(listening xrdp)"
  [[ "$now" == 127.0.0.1:3389 ]] || { echo "xrdp 应该只监听 127.0.0.1:3389，现在是 ${now:-没有监听}"; return; }
  now="$(listening xrdp-sesman)"
  [[ "$now" =~ $LOOPBACK$(sesman_port)$ ]] || { echo "xrdp-sesman 应该只监听本机的 $(sesman_port) 端口，现在是 ${now:-没有监听}"; return; }
  # 看进程实际的参数：服务可能由管理员自己的脚本启动，用的是另一份配置，那样 sesman.ini 里禁止 root 登录的设置就不起作用
  ! grep -qzixE -- '-c|--config' "/proc/$(systemctl show -p MainPID --value xrdp-sesman)/cmdline" 2>/dev/null \
    || { echo "xrdp-sesman 启动时用 -c 另外指定了配置文件，$SESMAN_INI 没有起作用"; return; }
  # 登录时 xrdp 先连 [::1] 上的 sesman，系统没有去它的路由才改用 127.0.0.1。和 sesman 实际监听的地址对不上，就登录不了
  case "$(ip -6 route get ::1 2>/dev/null || true)" in
    local*) [[ "$now" == "[::1]:"* ]] || { echo "xrdp-sesman 没有监听 [::1]，登录时 xrdp 会连不上它"; return; } ;;
    '')     [[ "$now" != "[::1]:"* ]] || { echo "xrdp-sesman 启动之后，系统关掉了 IPv6，登录时 xrdp 会连不上它"; return; } ;;
    *)      echo "只有 lo 接口关掉了 IPv6，登录时 xrdp 会连不上 xrdp-sesman。请执行 sudo sysctl -w net.ipv6.conf.lo.disable_ipv6=0，并改掉 /etc/sysctl.conf 或 /etc/sysctl.d/ 里的设置"; return ;;
  esac
  # 进程的用户组在启动时就定下了：加进 ssl-cert 组之后没有重启过的 xrdp，仍然读不到 TLS 私钥（管理员让它以 root 运行的除外）
  grep -qE "^Uid:[[:space:]]+0[[:space:]]|^Groups:.*\b$(getent group ssl-cert | cut -d: -f3)\b" \
    "/proc/$(systemctl show -p MainPID --value xrdp)/status" 2>/dev/null \
    || echo "正在运行的 xrdp 还没有读取 TLS 私钥的权限"
}

# 像客户端一样连一次本机的 xrdp：发 RDP 连接请求（X.224，要求 TLS），xrdp 选用 TLS 时再完成握手。
# 输出 tls、rdp（xrdp 选了旧式加密）、failed（用不了 TLS）；没有正常应答时不输出；没法检查时（例如还没装 python3）输出 skip
rdp_probe() {
  # 写完整路径：/usr/local/bin 里自己编译的 python3 可能没有 ssl 模块
  /usr/bin/python3 -I -c 'import socket, ssl' 2>/dev/null || { echo skip; return; }
  # 最多等 60 秒：xrdp 每写一行日志都要等它落盘，磁盘很忙时（例如刚装完软件）应答会很慢
  timeout --foreground 60 /usr/bin/python3 -I -c '
import socket, ssl
s = socket.create_connection(("127.0.0.1", 3389))
s.sendall(bytes.fromhex("030000130ee000000000000100080001000000"))
r = s.makefile("rb").read(19)     # 应答固定 19 字节，可能分几次到达
if len(r) == 19 and r[:6].hex() == "030000130ed0":
    if r[11] == 2 and r[15] == 0:
        print("rdp")
    else:
        try:
            c = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
            c.check_hostname, c.verify_mode = False, ssl.CERT_NONE
            c.wrap_socket(s)
            print("tls")
        except OSError:
            print("failed")
' 2>/dev/null || true
}

# 服务、监听、RDP 应答都正常；不正常时原因放在 PROBLEM 里
PROBLEM="" SECURITY=""
healthy() {
  PROBLEM="$(runtime_problem)"
  [[ -z "$PROBLEM" ]] || return 1
  SECURITY="$(rdp_probe)"
  [[ -n "$SECURITY" ]] || { PROBLEM="xrdp 没有正常应答 RDP 连接请求"; return 1; }
}

# 决定 xrdp 启动参数的文件：环境变量文件（管理员另外指定的可以写通配符）、服务文件和管理员附加的设置。不一定都存在。
# 附加的设置里没有 Exec…、Environment… 的（例如只改资源限制）不影响启动参数，不算
start_files() {
  local units=(/{etc,run,usr/local/lib,usr/lib}/systemd/system/xrdp{,-sesman}.service{,.d/*.conf})
  { printf '%s\n' /etc/{default,sysconfig}/xrdp
    grep -lsE '^[[:space:]]*(Exec|Environment)' "${units[@]}" || true
    sed -nE 's/^[[:space:]]*EnvironmentFile[[:space:]]*=[[:space:]]*-?(\/.*)/\1/p' "${units[@]}" 2>/dev/null || true; } | sort -u
}
# 启动参数里另外指定的端口或配置文件，它们优先于 xrdp.ini 和 sesman.ini
overrides() {
  # shellcheck disable=SC2046  # 不加引号，里面的通配符才会展开
  grep -siHE '^[^#;]*(XRDP_OPTIONS|SESMAN_OPTIONS|ExecStart)[[:space:]]*=(.*[[:space:]"'\''])?-(p|-port|c|-config)([[:space:]"'\'']|$)' $(start_files) || true
}
# 参数里的文件，有哪些在 xrdp 启动之后改过。软件包升级会换掉 /usr/lib 里的服务文件，那不算
changed_since_start() {
  find -L "$@" ! -path '*/usr/lib/*' -newerct "$(systemctl show --timestamp=us+utc -p InactiveExitTimestamp --value xrdp-sesman)" 2>/dev/null \
    | paste -sd' ' || true
}
# shellcheck disable=SC2046  # 不加引号，里面的通配符才会展开
start_sums() { cksum $(start_files) 2>/dev/null || true; }
STARTED_WITH=""   # 本脚本启动 xrdp 时，这些文件的校验值
# 决定启动参数的文件都没有改过的话，现在检查到的监听就是重启服务器后的监听；改过的话，要重启一次 xrdp 才知道。
# 和本脚本启动 xrdp 时的内容一样，就不看修改时间：安装途中系统时钟被调回去的话，文件会显得比 xrdp 启动得晚
# shellcheck disable=SC2046  # 同上
start_changed() { [[ -n "$STARTED_WITH" && "$(start_sums)" == "$STARTED_WITH" ]] || changed_since_start $(start_files); }

# 运行中的 xrdp-sesman 用的是现在的 sesman.ini。启动之后改过的话（例如以前的版本刚改好就被中断），让它重新读取，
# 不影响已有的会话；日志里看到它读取成功才算数
policy_loaded() {
  local since
  [[ -n "$(changed_since_start "$SESMAN_INI")" ]] || return 0
  since="$(date +@%s.%N)"
  systemctl kill --kill-whom=main -s HUP xrdp-sesman || return 1
  for _ in {1..10}; do
    sleep 0.5
    [[ "$(journalctl -u xrdp-sesman -o cat --since "$since" 2>/dev/null)" != *"configuration reloaded"* ]] || return 0
  done
  return 1
}

# 需要重启 xrdp 的原因放在 WHY 里，不需要时为空。不能只比较配置文件：可能已经写好配置，但运行中的 xrdp 还是旧的
restart_reason() {
  WHY="$(config_problem "$INI")$(config_problem "$SESMAN_INI")"
  if [[ -n "$WHY" ]]; then WHY="配置需要修改，现在是$WHY"; return; fi
  healthy || { WHY="$PROBLEM"; return; }
  policy_loaded || { WHY="sesman.ini 在 xrdp-sesman 启动之后改过，没能确认它已经重新读取，可能还允许 root 登录"; return; }
  WHY="$(start_changed)"
  [[ -z "$WHY" ]] || WHY="xrdp 启动之后，决定启动参数的文件改过，重启一次才知道会监听哪里：$WHY"
}
# 从头查一遍，开始时和最后各做一次：WHY 是需要重启 xrdp 的原因，running 是正在运行的会话
inspect() {
  local found
  restart_reason
  running="$(sessions)"
  found="$(overrides)"
  [[ -z "$found" ]] || refuse "xrdp 的启动参数里另外指定了端口或配置文件，启动时会盖过 xrdp.ini 里的监听地址，可能对外监听。请先去掉：
$found"
}

# 两个服务的开机启动状态，例如 disabled masked。xrdp-sesman 启动时会带起 xrdp，所以总是两个一起看
unit_states() { systemctl is-enabled xrdp xrdp-sesman 2>/dev/null | paste -sd' ' || true; }
# 都没有设为开机启动。后面四种是管理员自己的服务文件：没有 [Install]，本身是链接，另外有别的名字，是另一个服务的别名
not_enabled() { [[ "$(unit_states)" =~ ^((disabled|masked|static|linked|indirect|alias)\ ?){2}$ ]]; }
# 还有哪些单元会带起它们，例如管理员自己的 target 写了 Wants=xrdp.service。标准安装没有
pulled_by() {
  systemctl show -p WantedBy,RequiredBy,UpheldBy,BoundBy --value xrdp xrdp-sesman 2>/dev/null \
    | tr ' ' '\n' | grep -vE '^(xrdp(-sesman)?\.service)?$' | sort -u | paste -sd' ' || true
}
# 重启服务器后不会启动。有一个被 mask，两个就都启动不了；都没有 mask 的话，还要没有别的单元会带起它们
no_autostart() { not_enabled && [[ "$(unit_states)" == *masked* || -z "$(pulled_by)" ]]; }

# 开机启动的目录里和两个服务同名的东西。link 是指向它们的服务文件的链接，systemctl enable 建的就是这种；other 是指向别处的链接；
# file 不是链接。后两种不知道是谁放的、做什么用，不能删。systemd 只看链接的名字：有 other 也会开机启动 xrdp；file 则会忽略
boot_links() {   # boot_links link|other|file：每行一个
  local f kind
  for f in /etc/systemd/system/*.{wants,requires,upholds}/xrdp{,-sesman}.service; do
    if [[ ! -L $f ]]; then kind="file"
    # 服务文件在标准目录里；或者 /etc/systemd/system 里的服务文件也是链接，两个链接指向同一个文件
    elif [[ "$(cd "${f%/*}" && realpath -ms "$(readlink "$f")")" =~ ^(/etc|/run|(/usr(/local)?)?/lib)/systemd/system/"${f##*/}"$ \
      || ( -f $f && $f -ef /etc/systemd/system/${f##*/} ) ]]; then kind="link"
    else kind="other"
    fi
    if [[ $kind == "$1" && ( -e $f || -L $f ) ]]; then echo "$f"; fi
  done
}
# 取消开机启动，不影响正在运行的服务。不用 systemctl disable：它会把管理员自己放的链接也删掉，对已经 mask 的服务又不起作用
cancel_boot() { { boot_links link | xargs -rd '\n' rm -f; systemctl daemon-reload; } || true; }
# mask 之后系统还能不能启动。开机必需的单元要求（Requires=、BindsTo=）它们的话，systemd 会放弃启动整个系统，重启服务器后连 SSH
# 都登录不了。所以先让 systemd-analyze 按「已经 mask」预演一次；/run 里的这两个链接只给它看，不影响系统
can_mask() {
  mkdir -p /run/setup-xrdp
  ln -sf /dev/null /run/setup-xrdp/xrdp.service; ln -sf /dev/null /run/setup-xrdp/xrdp-sesman.service
  [[ "$(SYSTEMD_UNIT_PATH=/run/setup-xrdp: systemd-analyze verify --man=no default.target 2>&1 || true)" != *"Unit xrdp"?(-sesman)".service is masked"* ]]
}
# 先 cancel_boot 再用。不能 mask 的话，以前留下的也要解除
mask() { if can_mask; then systemctl mask "$@" >/dev/null 2>&1 || true; else release; fi; }
release() { systemctl unmask xrdp.service xrdp-sesman.service >/dev/null 2>&1 || true; }

# 停用 xrdp：现在停止，重启服务器也不会启动它。全部改好并通过自检之后才重新启用，
# 所以安装中、失败后、中断或断电重启后，都不会有没检查过的 xrdp 在监听
MUST_HOLD=0   # 1：现在退出的话，on_exit 要停用 xrdp。它正停用到一半，或者刚启动、还没有通过自检
hold() {
  MUST_HOLD=1
  # 先取消开机启动，再停止：停止的途中断电的话，重启服务器后也不会启动
  cancel_boot
  systemctl stop xrdp xrdp-sesman >/dev/null 2>&1 || true
  # mask 之后，安装包也不会启动它。管理员在 /etc/systemd/system 里放了完整的服务文件时不能 mask，只要不运行安装包，取消开机启动就够了
  mask xrdp.service xrdp-sesman.service
  MUST_HOLD=0
  not_enabled || die "停用不了 xrdp 服务（没能取消它的开机启动，也没能 mask），没有继续。它现在已经停止，但重启服务器后可能还会按原来的设置启动。
请检查 /etc/systemd/system 里的 xrdp.service、xrdp-sesman.service、*.wants 和 *.requires 目录里的同名链接，以及会带起它们的单元：$(boot_links other | paste -sd' ') $(pulled_by)"
  no_autostart || warn "没能取消 xrdp 的开机启动：$(pulled_by) 会带起它，又不能 mask。本脚本成功执行完之前，请不要重启服务器，否则它会按那时的设置启动，可能对外监听"
  [[ -z "$(exposed)" ]] || die "xrdp 服务已经停用，但还有不是由它启动的 xrdp 进程在监听。请用 sudo ss -tlnp 找到并结束它，再重新执行"
}

# 安装或重装 xrdp 软件包之前用：安装程序会启用并启动服务，那时还是对外监听的默认配置，只有 mask 能挡住
need_mask() {
  [[ "$(unit_states)" == "masked masked" ]] || die "没能 mask xrdp 服务，这时安装 xrdp 软件包的话，它会按默认配置对外监听，所以没有继续。
通常是因为 /etc/systemd/system 里有完整的 xrdp.service 或 xrdp-sesman.service：请先移走，执行完本脚本之后再放回去，并再执行一次本脚本"
  # 从旧系统升级上来、以前卸载过 xrdp 的，可能留着那时的 mask 记录：安装包看到记录就会解除 mask，连这里做的也一起解除，所以先删掉
  rm -f /var/lib/systemd/deb-systemd-helper-masked/xrdp{,-sesman}.service
}

# 没法继续时用。xrdp 需要重启（WHY）、又没有人在用桌面（running）的话，直接停用它。否则让它继续运行，
# 但它正在对外监听，或者按现在的设置下次启动可能对外监听的话，先取消开机启动：处理好之前重启服务器，也不会对外监听。
# 第二个参数不为空，说明还有别的设置不能在下次启动时生效，同样取消
refuse() {   # refuse 说明 [别的设置]
  if [[ "$(unit_states)" == *not-found* && -z "$(exposed)" ]]; then :   # 还没有安装，或者已经卸载，没有什么要停
  elif [[ -n "$WHY" && -z "$running" ]]; then hold
  elif [[ -n "$(exposed)$(overrides)$(start_changed)${2:-}" || "$(config_problem "$INI")$(config_problem "$SESMAN_INI")" == *@(port=|ListenAddress=|不完整)* ]]; then
    cancel_boot
    # 只取消的话，软件包升级时又会设回来，所以再 mask xrdp-sesman：正在运行的不受影响，但 xrdp 没有它就启动不了。
    # 不能 mask xrdp：没有服务需要 xrdp-sesman 了，systemd 会停掉它，会话就连不回去了
    mask xrdp-sesman.service
    if no_autostart; then
      warn "按现在的设置，xrdp 重启后可能对外监听或允许 root 登录，所以取消了它的开机启动，重启服务器的话远程桌面不会启动。处理好下面的问题之后，重新执行本脚本即可恢复"
    else
      warn "按现在的设置，xrdp 重启后可能对外监听或允许 root 登录，但没能取消它的开机启动（/etc/systemd/system 写不进去，或者还有别的链接、单元会带起它：$(boot_links other | paste -sd' ') $(pulled_by)）。处理好下面的问题之前，请不要重启服务器"
    fi
  fi
  die "$1"
}

on_exit() {   # 没有完成时，停用没有通过自检的 xrdp，并说明它现在的实际状态
  local rc=$? now
  if (( MUST_HOLD )); then
    trap '' INT TERM HUP                      # 停用之前不能再被打断
    systemctl stop xrdp xrdp-sesman || true   # 可能正在对外监听，马上停止（hold 要先花时间取消开机启动）
    hold
  elif (( rc == 0 || rc == 3 )); then return 0
  fi
  if (( rc == 130 )); then echo "[提示] 还没有全部完成就被中断了，请重新执行本脚本" >&2; fi
  now="$(exposed)"
  if [[ -n "$now" ]]; then
    warn "xrdp 现在仍然对外监听 $now。处理好上面的问题之前，请先在云安全组或防火墙里禁止外部访问这些端口"
  elif now="$(listening xrdp)"; [[ -n "$now" ]]; then
    echo "[提示] xrdp 仍在运行，只监听本机（$now）" >&2
  elif no_autostart; then
    echo "[提示] xrdp 目前处于停用状态，没有对外监听，重启服务器后也不会启动。处理好上面的问题后，重新执行本脚本即可继续" >&2
  fi
}

# ---------- 前置检查（除了停用可能对外监听的 xrdp、让 xrdp-sesman 重新读取配置，不改动系统） ----------
[[ $EUID -eq 0 ]] || die "请用 root 权限运行：sudo bash setup-xrdp.sh"
trap on_exit EXIT
# 没有这一行的话，按 Ctrl+C 时 on_exit 看到的退出码是 0；子程序（例如 apt）自己处理了 Ctrl+C 时，脚本还会继续往下执行。
# 只认第一个信号：SSH 断线时可能接连收到两个，第二个会打断 on_exit，就来不及停用 xrdp 了
trap 'trap "" INT TERM HUP; exit 130' INT TERM HUP
# shellcheck source=/dev/null
. /etc/os-release
[[ "${ID:-}" == ubuntu && "${VERSION_ID:-}" == 24.04 ]] \
  || die "本脚本只在 Ubuntu 24.04 上验证过，当前系统是：${PRETTY_NAME:-未知}"

DESKTOP_USER="${DESKTOP_USER:-${SUDO_USER:-}}"
[[ -n "$DESKTOP_USER" && "$DESKTOP_USER" != root ]] \
  || die "请用 --user 指定一个普通用户来登录桌面（不建议用 root），例如：sudo bash setup-xrdp.sh --user myuser"
if id "$DESKTOP_USER" >/dev/null 2>&1; then
  IFS=: read -r DESKTOP_USER _ uid _ _ _ shell < <(getent passwd "$DESKTOP_USER")
  [[ "$uid" != 0 ]] || die "用户 $DESKTOP_USER 的 UID 是 0，等同于 root；请用 --user 指定一个普通用户"
  [[ "$shell" != */nologin && "$shell" != */false ]] \
    || die "用户 $DESKTOP_USER 的登录 shell 是 $shell，这个账号被设为不允许登录；请换一个用户，或先执行 sudo chsh -s /bin/bash $DESKTOP_USER"
else
  [[ "$DESKTOP_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "用户名不合法：$DESKTOP_USER"
fi

inspect
installed xrdp || WHY="xrdp 还没有装好"   # 最后的自检不看这个：别的程序可能正好在升级它，服务仍然正常
# 留着指向别处的链接，xrdp 就会开机启动，没法先检查再启用；xrdp 不用重启的话，后面的 systemctl enable 也可能把它换掉
found="$(boot_links other)"
[[ -z "$found" ]] || refuse "开机启动的目录里有和 xrdp 同名、但指向别处的链接，不知道是做什么用的，没有删除。请确认之后移走，再重新执行本脚本：
$found"
if [[ -n "$WHY" ]]; then
  occupied="$(ss -Htlnp "( sport = :3389 or sport = :$(sesman_port) )" | grep -vE '"xrdp(-sesman)?"' || true)"
  [[ -z "$occupied" ]] || refuse "xrdp 要用的端口已被其他程序占用，请先停用它再运行本脚本：
$occupied"
  # 重启 xrdp 会让已有的桌面会话失联，之后再连会「连上就断」，所以停下来让用户先注销
  [[ -z "$running" ]] || refuse "需要重启 xrdp（$WHY），但有正在运行的远程桌面会话，重启会让它们失联，之后再连会「连上就断」。本次没有修改配置，也没有停止 xrdp。
正在运行的会话：
$running
请先在远程桌面里注销（Applications → Log Out），再通过 SSH 重新运行本脚本；
如果进不了桌面，可以通过 SSH 执行 sudo kill <PID>，逐个结束上面的会话（未保存的内容会丢失）。"
fi

mapfile -t MISSING < <(missing "${PKGS[@]}")
free_mb() { df -Pm "${1:-/}" | awk 'NR==2 {print $4}'; }   # 剩余空间，默认看根分区
# 桌面部分约占 2.8 GB，输入法约 0.3 GB（Firefox 另需约 1.5 GB，不够时会跳过）。
# 上次装到一半的服务器（xrdp 还被 mask 着）已经用掉一部分，不能再按全新安装要求
if ! installed xfce4 && (( $(free_mb) <= 3500 )) && [[ "$(unit_states)" != "masked "* ]]; then
  refuse "根分区剩余空间不足 3.5 GB"
fi
(( $(awk '/^MemTotal:/ {print $2}' /proc/meminfo) > 1800 * 1024 )) || warn "内存不足 2 GB，桌面可能会比较卡"

if [[ -n "$WHY" ]]; then hold; fi
installed xrdp || need_mask

# ---------- 登录用户和密码（先问完，后面就不用守着了） ----------
if ! id "$DESKTOP_USER" >/dev/null 2>&1; then
  log "创建用户 $DESKTOP_USER"
  useradd -m -s /bin/bash "$DESKTOP_USER"
fi
HOME_DIR="$(getent passwd "$DESKTOP_USER" | cut -d: -f6)"
as_user() { runuser -u "$DESKTOP_USER" -- env "HOME=$HOME_DIR" "$@"; }
user_has() { as_user test -e "$1" -o -L "$1"; }
as_user test -w "$HOME_DIR/." || die "用户 $DESKTOP_USER 的家目录 $HOME_DIR 不存在或不可写，桌面会启动不了"

# 账号的密码状态：ok 可用；unset 从未设置；locked 有密码但被锁定（passwd -l、usermod -L）；empty 空密码；unknown 不是本机账号
password_state() {
  local entry
  entry="$(getent shadow "$DESKTOP_USER")" || { echo unknown; return; }
  case "$(cut -d: -f2 <<<"$entry")" in
    '') echo empty ;;
    '!'|'!!'|'*'|'!*') echo unset ;;
    '!'*) echo locked ;;
    '*'*) echo unset ;;
    *) echo ok ;;
  esac
}

PW_STATE="$(password_state)"
if [[ $PW_STATE == ok ]]; then
  log "用户 $DESKTOP_USER 已有密码，远程桌面就用这个密码登录"
elif [[ $PW_STATE != unknown ]] && { : </dev/tty; } 2>/dev/null; then
  log "为用户 $DESKTOP_USER 设置远程桌面登录密码"
  echo "这是该用户的 Ubuntu 系统密码，sudo 也会用到；SSH 允许密码登录的话，也能用它登录 SSH。请用足够复杂的密码"
  answer=yes
  if [[ $PW_STATE == locked ]]; then
    warn "这个用户原来有密码，但已被锁定（passwd -l 或 usermod -L）。设置新密码会同时解除锁定"
    read -rp "输入 yes 继续设置，直接回车跳过: " answer </dev/tty
  fi
  while [[ "$answer" == yes ]]; do
    IFS= read -rsp "输入密码（至少 8 位）: " pw1 </dev/tty; echo >&2
    IFS= read -rsp "再输入一次: " pw2 </dev/tty; echo >&2
    [[ "$pw1" == "$pw2" ]] || { warn "两次输入不一致，请重新输入"; continue; }
    (( ${#pw1} >= 8 ))     || { warn "密码至少 8 位，请重新输入"; continue; }
    printf '%s:%s\n' "$DESKTOP_USER" "$pw1" | chpasswd || { warn "系统没有接受这个密码，请换一个"; continue; }
    break
  done
  unset pw1 pw2
fi

# ---------- 安装软件包 ----------
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1
APT=(apt-get -y -o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
retry() {
  local i
  for i in 1 2 3; do
    "$@" && return 0
    if (( i < 3 )); then warn "命令失败（第 $i 次），15 秒后重试：$*"; sleep 15; fi
  done
  return 1
}
apt_update() { retry "${APT[@]}" update; }
install_pkgs() {
  local state
  "${APT[@]}" install "$@" && return 0
  # 上次安装时断电等原因，会留下没装完的软件包，apt 拒绝继续，要先补完（不允许删除软件包）。下载失败等原因不用修。
  # 桌面已经装齐、只是在装可选的软件时，除非 dpkg 被中断过，否则不修：多半是和本脚本无关的软件包缺依赖，由管理员决定
  if state="$("${APT[@]}" check 2>&1)"; then return 1; fi
  (( ${#MISSING[@]} )) || [[ "$state" == *"dpkg was interrupted"* ]] || return 1
  warn "有软件包上次没有装完，先补完再继续"
  dpkg --force-confdef --force-confold --configure -a || true
  "${APT[@]}" --fix-broken --no-remove install && "${APT[@]}" install "$@"
}

if (( ${#MISSING[@]} )); then
  # 新买的云主机首次开机时，cloud-init 和自动更新可能正在占用 apt
  if command -v cloud-init >/dev/null 2>&1 && [[ "$(cloud-init status 2>/dev/null || true)" == *"status: running"* ]]; then
    log "等待云主机首次启动的初始化（cloud-init）完成…"
    timeout --foreground 900 cloud-init status --wait >/dev/null 2>&1 || true   # --foreground：等待时按 Ctrl+C 能马上停下
  fi
  log "安装 XFCE 桌面和 xrdp（需要几分钟；期间提示 xrdp 服务 masked、preset failed 是正常的，配好后会启用）"
  apt_update || die "apt-get update 失败，请检查网络或软件源"
  # --no-upgrade：只装缺少的，不顺带升级已经装好的
  retry install_pkgs --no-upgrade "${PKGS[@]}" || die "安装软件包失败，原因见上面 apt 的输出"
  MISSING=()
fi

# ---------- 准备用户的桌面 ----------
user_file() {   # 以桌面用户的身份写一个新文件，内容来自标准输入；已经有这个文件就不动
  if user_has "$1"; then return 0; fi
  as_user mkdir -p "${1%/*}" && as_user tee "$1.tmp" >/dev/null && as_user sync "$1.tmp" && as_user mv -fT "$1.tmp" "$1"
}

XS="$HOME_DIR/.xsession"
if ! as_user grep -qsE '^[^#]*(xfce4-session|startxfce4)' "$XS"; then   # 已经会启动 XFCE 的不动，里面可能有用户自己的设置
  if user_has "$XS"; then
    XS_BAK="$XS.bak.$(date +%Y%m%d%H%M%S)"
    as_user mv -T "$XS" "$XS_BAK"
    warn "$XS 原来的内容已备份到 $XS_BAK（这个用户的其他图形会话也会用到 .xsession）"
  fi
  user_file "$XS" <<<'exec xfce4-session'
fi

# Ubuntu 24.04 每次用 apt 装软件或自动更新后，needrestart 会自动重启用到旧库的服务，
# 重启 xrdp 同样会让已有的桌面会话失联，所以让它跳过 xrdp（下次重启系统时自然会用上新库）。
# 设置里已经提到 xrdp 的不动；不想跳过时，把下面这个文件里的那一行注释掉即可，本脚本不会再改回去
if [[ -d /etc/needrestart/conf.d ]] && ! grep -rqs xrdp /etc/needrestart; then
  # shellcheck disable=SC2016  # 这是 Perl 代码，$ 不需要展开
  printf '\n%s\n' '$nrconf{override_rc}{qr(^xrdp)} = 0;' >>/etc/needrestart/conf.d/setup-xrdp.conf   # 加在末尾：文件里可能有管理员自己的设置
fi

# ---------- 配置 xrdp ----------
usermod -aG ssl-cert xrdp   # xrdp 以 xrdp 用户运行，需要读取 TLS 证书私钥
LOG_HINT="请查看日志：journalctl -u xrdp -u xrdp-sesman -n 50；/var/log/xrdp.log；/var/log/xrdp-sesman.log"
if [[ -n "$WHY" ]]; then
  log "配置并启动 xrdp（原来的状态：$WHY）"
  configure
  MUST_HOLD=1   # 从这里开始，没有通过自检就退出的话（包括被 Ctrl+C 中断），on_exit 会停用它
  found="$(boot_links file)"
  [[ -z "$found" ]] || warn "开机启动的目录里有和 xrdp 同名的文件，它不是链接，systemd 不会用它，没有改动。请自行确认它的用途：
$found"
  # 通过自检之后才设为开机启动。取消不了的话就不启动：刚启动时断电，重启服务器后它会不经检查就对外监听。
  # hold 里已经取消过，但装软件的几分钟里，别的程序可能又启用了它，所以解除 mask 之前再取消一次
  cancel_boot
  release
  not_enabled || die "取消不了 xrdp 的开机启动，所以没有启动它。请检查 /etc/systemd/system/multi-user.target.wants 能不能写入"
  systemctl restart xrdp-sesman xrdp || true   # 有没有启动成功，由下面的自检判断
  STARTED_WITH="$(start_sums)"                 # 启动之后才取：管理员的环境变量文件可能是启动时生成的
  deadline=$(( SECONDS + 15 ))
  # 对外监听时不再等，马上停用。可能刚好在前后两步检查之间才开始监听，所以重查一次，报的原因才对
  until healthy || { [[ -n "$(exposed)" ]] && ! healthy; } || (( SECONDS >= deadline )); do sleep 1; done
  [[ -z "$PROBLEM" ]] || die "xrdp 没有通过自检：$PROBLEM。$LOG_HINT"
  MUST_HOLD=0
else
  log "xrdp 的配置和运行状态都符合要求，无需重启（已有的桌面会话不受影响）"
  release   # 正在运行、但被 mask 的服务，重启服务器后会启动不了
fi

# 分成两条：xrdp.service 是管理员自己的服务的别名时，systemctl 会拒绝启用它，写在一起的话另一个也启用不了。有没有设置成功，最后再检查
systemctl enable xrdp >/dev/null 2>&1 || true
systemctl enable xrdp-sesman >/dev/null 2>&1 || true

# TLS 证书。配置文件到这里已经是完整的，才知道用的是哪个证书；xrdp 每次有新连接都重新读取证书，换了不用重启
CERT="$(ini_get "$INI" Globals certificate)"; [[ $CERT == /* ]] || CERT=/etc/xrdp/cert.pem   # xrdp 的默认值
KEY="$(ini_get "$INI" Globals key_file)";     [[ $KEY == /* ]]  || KEY=/etc/xrdp/key.pem
cert_problem() {   # 证书的问题，没有问题时不输出
  local cert key
  cert="$(runuser -u xrdp -- openssl x509 -in "$CERT" -noout -pubkey 2>/dev/null || true)"
  key="$(runuser -u xrdp -- openssl pkey -in "$KEY" -pubout -passin pass: 2>/dev/null || true)"
  if [[ -z "$cert" ]]; then echo "xrdp 读不到证书 $CERT，或者它已损坏"
  elif [[ -z "$key" ]]; then echo "xrdp 读不到私钥 $KEY，或者它已损坏"
  elif [[ "$cert" != "$key" ]]; then echo "证书 $CERT 和私钥 $KEY 不配对"
  elif ! openssl x509 -in "$CERT" -noout -checkend 0 >/dev/null 2>&1; then echo "证书 $CERT 已过期"
  fi
}
CERT_PROBLEM="$(cert_problem)"
# 系统自带的自签证书是安装软件包时生成的。那时中断会留下空文件或不对的权限，软件包以后也不会修正；管理员自己的证书不动
if [[ -n "$CERT_PROBLEM" \
  && "$(readlink -f "$CERT") $(readlink -f "$KEY")" == "/etc/ssl/certs/ssl-cert-snakeoil.pem /etc/ssl/private/ssl-cert-snakeoil.key" ]]; then
  log "系统自带的自签证书不能用（$CERT_PROBLEM），重新生成"
  make-ssl-cert generate-default-snakeoil --force-overwrite || true
  CERT_PROBLEM="$(cert_problem)"
fi

# 以前的公网模式会在 UFW 里放行 3389。带着本脚本备注的规则删掉；其他规则分不清是谁加的，只提醒
if command -v ufw >/dev/null 2>&1; then
  if [[ "$(ufw show added 2>/dev/null || true)" == *"ufw allow 3389/tcp comment 'setup-xrdp'"* ]]; then
    log "删除以前的公网模式添加的防火墙规则"
    ufw delete allow 3389/tcp comment setup-xrdp >/dev/null || warn "删除失败，请手动执行：sudo ufw delete allow 3389/tcp"
  fi
  if ufw show added 2>/dev/null | grep -E '^ufw (allow|limit) .*\b3389\b'; then
    warn "防火墙里还有上面这些放行 3389 的规则，不是本脚本加的（或是旧版脚本加的），没有改动；xrdp 只监听本机，用不到它们，可以自行删除"
  fi
fi

# ---------- 减轻卡顿 ----------
# 云主机没有显卡，XFCE 的窗口合成器（阴影、半透明）全靠 CPU 绘制，关掉它能省下这部分开销。
# 每个用户只关一次：之后用户在「设置 → 窗口管理器微调 → 合成器」里重新打开的话，重复执行脚本不会再改
TUNED="$HOME_DIR/.config/xfce4/.setup-xrdp-compositor-off"
if ! user_has "$TUNED"; then
  # 用户已经登录时要通过他正在用的 D-Bus 修改，否则会被正在运行的 xfconfd 覆盖
  USER_BUS="/run/user/$(id -u "$DESKTOP_USER")/bus"
  if [[ -S $USER_BUS ]]; then BUS=(env "DBUS_SESSION_BUS_ADDRESS=unix:path=$USER_BUS"); else BUS=(dbus-run-session --); fi
  if as_user timeout 30 "${BUS[@]}" xfconf-query -c xfwm4 -p /general/use_compositing -n -t bool -s false >/dev/null 2>&1 \
    && user_file "$TUNED" </dev/null; then
    log "已为用户 $DESKTOP_USER 关闭 XFCE 的窗口合成器（阴影和半透明），减轻卡顿"
  else
    warn "没能关闭 XFCE 的窗口合成器，不影响使用；可以在桌面的「设置 → 窗口管理器微调 → 合成器」里手动关闭"
  fi
fi

# ---------- 中文输入法 ----------
# Fcitx5 拼音。登录桌面时由 im-config 按用户的 ~/.xinputrc 设好环境变量并启动它
FCITX="$HOME_DIR/.config/fcitx5"
IM_UNFINISHED="$FCITX/.setup-xrdp-unfinished"   # 标记：给还没有用过 Fcitx5 的用户配置输入法，还没有配完

existing_im() {   # 用户已有的其他输入法或输入法设置，没有时不输出
  local files pkg replaced=()
  # 前面换掉的 .xsession 里有输入法设置的，也算用户已有的选择，直到他用 ~/.xinputrc 另外指定
  user_has "$HOME_DIR/.xinputrc" || replaced=("$HOME_DIR"/.xsession.bak.*)
  # 这些变量已经在别处设好的话，im-config 就不会启动输入法
  files="$(as_user grep -lsE '^[^#]*((GTK|QT|CLUTTER|SDL)_IM_MODULE|XMODIFIERS)=' \
    "$HOME_DIR"/{.profile,.xsessionrc,.xsession} "${replaced[@]}" /etc/environment /etc/profile /etc/profile.d/*.sh | paste -sd' ' || true)"
  if [[ -n "$files" ]]; then echo "$files"
  elif user_has "$HOME_DIR/.xinputrc"; then
    [[ "$(as_user grep -svE '^[[:space:]]*(#|$)' "$HOME_DIR/.xinputrc" || true)" == "run_im fcitx5" ]] || echo "$HOME_DIR/.xinputrc"
  else
    for pkg in fcitx-bin scim uim hime gcin; do if installed "$pkg"; then echo "$pkg"; return; fi; done
    # 安装 XFCE 会顺带装上 IBus（lightdm → unity-greeter → ibus），那只是框架，打不了中文。另外装了输入引擎才算在用
    find /usr/share/ibus/component -name '*.xml' 2>/dev/null \
      | grep -vE '/(dconf|gtkextension|gtkpanel|memconf|simple)\.xml$' | paste -sd' ' || true
  fi
}

setup_im() {
  local choice need
  user_has "$FCITX/profile" || user_file "$IM_UNFINISHED" </dev/null || return 1
  mapfile -t need < <(missing "${IM_PKGS[@]}")
  if (( ${#need[@]} )); then
    log "安装 Fcitx5 中文拼音输入法"
    (( $(free_mb) > 500 )) || { warn "根分区剩余空间不足 500 MB"; return 1; }
    { apt_update && retry install_pkgs --no-install-recommends --no-remove "${need[@]}"; } || return 1
  fi
  # 用户已经用过 Fcitx5 的话，保留他自己的设置。有标记、里面又只有一个键盘布局的不算：那是上次没有配完，用户登录桌面后 Fcitx5 自动存的
  if user_has "$IM_UNFINISHED" \
    && ! as_user awk '/^\[/ {item = /Items/} /Items\/1\]/ || item && /^Name=/ && !/=keyboard-/ {own = 1} END {exit !own}' "$FCITX/profile" 2>/dev/null; then
    if pgrep -u "$DESKTOP_USER" -x fcitx5 >/dev/null; then
      warn "用户 $DESKTOP_USER 的 Fcitx5 正在运行，它退出时会盖掉新写的设置。请先注销远程桌面"
      return 1
    fi
    if user_has "$FCITX/profile"; then as_user mv -T "$FCITX/profile" "$FCITX/profile.bak.$(date +%Y%m%d%H%M%S)" || return 1; fi
    # 切换键：Ctrl+空格，或者单独按一下左 Shift（Mac 上 Ctrl+空格 可能被系统占用）
    user_file "$FCITX/config" <<<$'[Hotkey/TriggerKeys]\n0=Control+space\n1=Shift_L' || return 1
    # 不要把键盘布局改成美式，沿用远程桌面客户端的
    user_file "$FCITX/conf/xcb.conf" <<<'Allow Overriding System XKB Settings=False' || return 1
    user_file "$FCITX/profile" <<<$'[Groups/0]\nName=Default\nDefault Layout=us\nDefaultIM=pinyin\n
[Groups/0/Items/0]\nName=keyboard-us\n\n[Groups/0/Items/1]\nName=pinyin\n\n[GroupOrder]\n0=Default' || return 1
  fi
  choice=$'# 由 setup-xrdp.sh 生成，可以用 im-config 更改\nrun_im fcitx5'
  user_file "$HOME_DIR/.xinputrc" <<<"$choice"$'\n'"# im-config signature: $(md5sum <<<"$choice")" && as_user rm -f "$IM_UNFINISHED"
}

OTHER_IM="$(existing_im)"
if [[ -n "$OTHER_IM" ]]; then
  IM_STATUS="没有配置 Fcitx5 拼音，因为已有其他输入法或设置（$OTHER_IM）。想改用它的话，请在 ~/.xinputrc 里只写一行 run_im fcitx5（括号里是设置环境变量的文件时，还要去掉那些变量），再重新执行"
elif ! setup_im; then
  IM_STATUS="没有装好"
  TODO+=("中文输入法没有装好，远程桌面不受影响。原因见上面的输出，处理后重新执行本脚本即可（apt 提示 Unmet dependencies 的话，先执行 sudo apt --fix-broken install）")
elif ! as_user grep -qs '^Name=pinyin' "$FCITX/profile"; then
  IM_STATUS="Fcitx5，沿用用户自己的设置（里面没有拼音，可以在「Fcitx 配置」里添加）"
else
  # xrdp 0.9 只接收键盘上有的字符，客户端本地输入法打出来的中文会被丢掉
  IM_STATUS="Fcitx5 拼音，默认按 Ctrl+空格 或单独按一下左 Shift 切换中英文（自己在 Fcitx5 里改过按键的，以改过的为准）。
           你自己的电脑要保持英文输入法（刚装好时，已经登录的桌面要注销后重新登录才能用）"
  # 终端按服务器的默认语言决定文字编码，其他图形程序不受影响。云镜像默认就是 UTF-8，有的精简镜像没有设置。
  # 用 su 登录一次来查，它和 xrdp 一样读取 PAM 的设置和 /etc/profile。charset 后面第一个词是起作用的变量，最后一个是编码。
  # 拿到这一行就不再等：用户的 ~/.profile 里启动的后台程序可能一直占着输出
  # shellcheck disable=SC2016  # 由登录后的 shell 展开
  CHARSET="$(timeout 30 su - "$DESKTOP_USER" -s /bin/sh -c 'echo charset ${LC_ALL:+LC_ALL} ${LC_CTYPE:+LC_CTYPE} LANG $(locale charmap)' </dev/null 2>/dev/null \
    | timeout 30 grep -m1 -oP 'charset \K.*' || true)"
  if [[ -z "$CHARSET" ]]; then
    IM_STATUS+="。
           没能确认终端的文字编码（可能是用户的 ~/.profile 执行太久或者中途退出，那样桌面也可能打不开），请登录桌面，在终端里试打一次中文"
  elif [[ "$CHARSET" != *" UTF-8" ]]; then
    TODO+=("服务器的默认语言不是 UTF-8，XFCE 终端里打不了中文。请执行 echo ${CHARSET%% *}=C.UTF-8 | sudo tee -a /etc/default/locale（/etc/profile、/etc/profile.d 或 ~/.profile 里也设了 ${CHARSET%% *} 的话，要改那里），再注销并重新登录桌面")
  fi
fi

# ---------- 安装浏览器 ----------
# Ubuntu 24.04 的 Firefox 只有 snap 版。装不上不影响远程桌面，所以不中止，只列为待处理
install_firefox() {
  { installed snapd || { apt_update && retry install_pkgs snapd; }; } \
    && timeout --foreground 900 snap wait system seed.loaded && retry snap install firefox
}
if (( INSTALL_BROWSER )) && ! snap list firefox >/dev/null 2>&1; then
  if (( $(free_mb) < 2000 )); then
    TODO+=("根分区剩余空间不足 2 GB，没有安装 Firefox。腾出空间后重新执行本脚本；不需要浏览器的话，加上 --no-browser")
  else
    log "安装 Firefox 浏览器（连同依赖约 1.5 GB，需要几分钟）"
    install_firefox || TODO+=("Firefox 没有装好，远程桌面不受影响。可以稍后重新执行本脚本；不需要浏览器的话，加上 --no-browser")
  fi
fi
BROWSER="没有安装 Firefox"
if snap list firefox >/dev/null 2>&1; then
  BROWSER=Firefox
  # 设为 XFCE 的默认浏览器，免得第一次点「Web Browser」时先弹出选择框
  HELPERS="$HOME_DIR/.config/xfce4/helpers.rc"
  if ! as_user grep -qs '^WebBrowser=' "$HELPERS"; then
    { as_user mkdir -p "${HELPERS%/*}" && printf '\nWebBrowser=firefox\n' | as_user tee -a "$HELPERS" >/dev/null; } \
      || warn "没能把 Firefox 设为默认浏览器，不影响使用"
  fi
fi

# ---------- 检查账号能不能登录远程桌面 ----------
# 这几种情况 xrdp 都会拒绝登录（规则同 PAM 的 pam_unix 和 xrdp 的 access.c），它也不支持在登录时改密码
account_problems() {
  local entry last max expire today group
  case "$(password_state)" in
    unknown) echo "不是本机账号，查不到它的密码状态，不能确认能否登录。请实际登录一次确认" ;;
    unset)   echo "还没有密码。请执行 sudo passwd $DESKTOP_USER" ;;
    empty)   echo "密码是空的，不输密码就能登录。请执行 sudo passwd $DESKTOP_USER" ;;
    locked)  echo "密码被锁定。沿用原密码：sudo passwd -u $DESKTOP_USER；换新密码：sudo passwd $DESKTOP_USER" ;;
  esac
  entry="$(getent shadow "$DESKTOP_USER" || true)"
  IFS=: read -r _ _ last _ max _ _ expire _ <<<"$entry"
  today=$(( $(date +%s) / 86400 ))
  if [[ -n "$expire" ]] && (( today >= expire )); then
    echo "账号已过期。取消过期时间：sudo chage -E -1 $DESKTOP_USER"
  fi
  if [[ "$last" == 0 ]] || { [[ -n "$last" && -n "$max" ]] && (( max >= 0 && today - last > max )); }; then
    echo "密码已过期，必须先改密码。请执行 sudo passwd $DESKTOP_USER"
  fi
  group="$(ini_get "$SESMAN_INI" Security TerminalServerUsers)"
  if getent group "$group" >/dev/null 2>&1 \
    || [[ "$(ini_get "$SESMAN_INI" Security AlwaysGroupCheck)" =~ ^(1|[Tt][Rr][Uu][Ee]|[Oo][Nn]|[Yy][Ee][Ss])$ ]]; then
    [[ " $(id -nG "$DESKTOP_USER") " == *" $group "* ]] \
      || echo "不在允许登录远程桌面的用户组 $group 里。请执行 sudo groupadd -f $group && sudo gpasswd -a $DESKTOP_USER $group"
  fi
}
while read -r problem; do TODO+=("账号 $DESKTOP_USER $problem"); done < <(account_problems)
XORG_CONF="$(ini_get "$SESMAN_INI" Xorg param all | grep -xA1 -- -config | tail -n1 || true)"   # 相对路径从 /etc/X11 开始
[[ -z "$XORG_CONF" ]] || (cd /etc/X11 && [[ -f "$XORG_CONF" ]]) \
  || TODO+=("找不到 $SESMAN_INI 里 [Xorg] 段的 -config 指定的文件 $XORG_CONF，桌面会启动不了。请改正它；软件包自带的 xrdp/xorg.conf 丢了的话，执行 sudo apt-get install --reinstall -o Dpkg::Options::=--force-confmiss xorgxrdp")
(( $(free_mb "$HOME_DIR") >= 100 )) || TODO+=("磁盘快满了，$HOME_DIR 所在的分区只剩不到 100 MB。用完后桌面会启动不了，请先腾出空间")

# ---------- 最后的自检和结果 ----------
# 和开始时一样，从头再查一遍。装输入法和浏览器要好几分钟，这期间配置可能被别的程序改掉，要到重启服务器之后才生效
inspect
if [[ -n "$WHY" ]]; then   # 不去改回来：还不知道是谁改的
  refuse "最后的自检没有通过：$WHY。
之前已经检查通过，后来又变了，可能是别的程序或人（例如配置管理工具）改动了 $INI、$SESMAN_INI 或 xrdp 服务。本脚本没有改回去，请先查明原因，再重新执行本脚本。$LOG_HINT${running:+
有正在运行的远程桌面会话，所以没有停止 xrdp。请先注销，再重新执行本脚本：
$running}" "$(config_problem "$SESMAN_INI")"
fi
# 开机启动：两个服务的状态分开看。启用一个就够了，它会带起另一个；但是有一个被 mask 的话，两个都启动不了
boot="$(unit_states)"
[[ " $boot " == *" enabled "* && "$boot" != *@(masked|not-found|bad)* ]] \
  || TODO+=("开机自动启动没有设置成功（xrdp 和 xrdp-sesman 的状态是 ${boot:-查不到}），重启服务器后远程桌面可能不会启动。请执行 sudo systemctl unmask xrdp xrdp-sesman 和 sudo systemctl enable xrdp 查看原因，处理好后重新执行本脚本")
[[ $SECURITY != failed ]] || die "xrdp 的 TLS 握手失败，客户端连不上。${CERT_PROBLEM:-$LOG_HINT}"
CHECKED="、RDP 应答和 TLS 握手"
if [[ $SECURITY == skip ]]; then
  CHECKED="；没能检查 RDP 应答和 TLS 握手"
  TODO+=("没能检查 xrdp 能不能应答 RDP 连接、完成 TLS 握手，因为 /usr/bin/python3 运行不了。请执行 /usr/bin/python3 -c 'import socket, ssl' 查看原因，处理好后重新执行本脚本")
elif [[ $SECURITY == rdp ]]; then
  CHECKED="、RDP 应答（没有用上 TLS）"
  TODO+=("xrdp 没有用上 TLS，只能使用旧式的 RDP 加密，Windows App 可能连不上。请检查 xrdp.ini 里的 security_layer、certificate 和 key_file，以及证书文件的内容和权限${CERT_PROBLEM:+（$CERT_PROBLEM）}")
elif [[ "$CERT_PROBLEM" == *已过期 ]]; then   # 握手成功了，说明证书和私钥都能用，只剩过期的问题
  TODO+=("$CERT_PROBLEM。请换上新的证书，不需要重启 xrdp")
fi

RESULT="安装完成"
(( ${#TODO[@]} == 0 )) || RESULT="远程桌面服务已启动，但还有 ${#TODO[@]} 件事要处理（见下面的「待处理」）"
cat <<EOF

==================================================================
 $RESULT
 远程桌面：XFCE + xrdp，只监听本机（xrdp $(listening xrdp)，xrdp-sesman $(listening xrdp-sesman)）
 登录用户：$DESKTOP_USER，密码是这个用户的 Ubuntu 登录密码
 中文输入：$IM_STATUS
 浏览器：$BROWSER
 连接方法：用 SSH 隧道转发到这台服务器的 127.0.0.1:3389，再用远程桌面客户端连接隧道的本地端口
 已检查：服务、全部监听地址、配置文件、开机启动、账号状态$CHECKED。没有实际登录桌面，请连接一次确认
==================================================================
EOF
if (( ${#TODO[@]} )); then
  echo "待处理："
  printf ' * %s\n' "${TODO[@]}"
  exit 3
fi
