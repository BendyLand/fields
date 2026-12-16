#!/usr/bin/env nu

# ^ls -la | ^sed '1d' | ./fields -k perm,links,user,group,size,month,day,time,name | from json | print
# ^free -h | ./fields | from json | print
# ^ip addr | ^sed -n '1,6p' | ./fields | from json | print
# ^ping -c 3 -i 0.1 127.0.0.1 | ^sed -n '2,4p' | ./fields | from json | print
# ^df -h | ./fields | from json | print
# ^ss -tuln | ./fields | from json | print
# ^xrandr | ./fields | from json | print
# ^ps aux | ^head -n 15 | ./fields | from json | print
^lsblk | ./fields | from json | print
# ^sed -n '1,56p' /proc/cpuinfo | ./fields | from json | print
# ^lscpu | ./fields | from json | print
# ^grep -rn "proc" . | ^head -n 15 | ./fields | from json | print
