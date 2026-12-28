# A fresh install whose serial number cannot be read gets a random Wi-Fi
# password (be7000-wifi-defaults, miwrt-wifi-defaults on the Redmi AC2100).
# It is printed nowhere, so every login shows it: over SSH from a LAN port,
# or on the serial console. Once no network uses it any more the note and
# the file go.
miwrt_wifi_key() {
	local f=/etc/miwrt-wifi-key k
	[ -r "$f" ] || return 0
	IFS= read -r k < "$f" || return 0
	[ -n "$k" ] || return 0
	if ! uci -q show wireless 2>/dev/null | grep -qF ".key='$k'"; then
		rm -f "$f" 2>/dev/null
		return 0
	fi
	case "$(uci -q get luci.main.lang)" in
	ru*)
		echo " Пароль Wi-Fi этого роутера: $k"
		echo " Он создан при первом запуске и больше нигде не записан. Смените его:"
		echo " в LuCI, Сеть, Wi-Fi, или в помощнике настройки." ;;
	zh*)
		echo " 本路由器的 Wi-Fi 密码: $k"
		echo " 密码在首次启动时随机生成，没有印在任何地方。请修改:"
		echo " LuCI, 网络, 无线，或使用设置向导。" ;;
	*)
		echo " Wi-Fi password of this router: $k"
		echo " It was made at the first start and is written nowhere else. Change it:"
		echo " LuCI, Network, Wireless, or the setup assistant." ;;
	esac
	echo
}
miwrt_wifi_key
unset -f miwrt_wifi_key
