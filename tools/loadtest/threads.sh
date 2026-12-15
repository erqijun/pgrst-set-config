#!/bin/sh
# 输出指定进程每个线程的 "线程号 累计CPU时间"（单位是 1/100 秒）
# 用法: sh threads.sh <进程号>   需要在带 --pid=host 的容器里运行
for t in /proc/"$1"/task/*; do
  awk '{print $1, $14+$15}' "$t/stat" 2>/dev/null
done
