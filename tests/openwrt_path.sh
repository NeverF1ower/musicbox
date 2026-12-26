#!/usr/bin/env bash
# 供路由器脚本的测试 source 使用
openwrt_path() {  # 目录
    local c b; b=$(command -v busybox) || return 1
    mkdir -p "$1"
    for c in ash awk basename cat chmod chown clear cmp cp cut date df dirname echo expr find grep gunzip gzip head hexdump id kill ln ls \
             md5sum mkdir mktemp mv netstat nslookup pgrep printf ps readlink rm rmdir sed seq sh sha256sum sleep sort tail tar tee test \
             touch tr uname uniq wc xargs; do ln -sf "$b" "$1/$c"; done
}
