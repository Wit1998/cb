# CodeBuddy 流量监控 · Makefile

.PHONY: help install start stop restart status logs open \
        proxy-start proxy-stop cert-info \
        analyze clean purge doctor

help:           ; @./cbm.sh help

install:        ; @./cbm.sh install
start:          ; @./cbm.sh start
stop:           ; @./cbm.sh stop
restart:        ; @./cbm.sh restart
status:         ; @./cbm.sh status
logs:           ; @./cbm.sh logs
open:           ; @./cbm.sh open
proxy-start:    ; @./cbm.sh proxy-start
proxy-stop:     ; @./cbm.sh proxy-stop
cert-info:      ; @./cbm.sh cert-info
analyze:        ; @./cbm.sh analyze
clean:          ; @./cbm.sh clean
purge:          ; @./cbm.sh purge
doctor:         ; @./cbm.sh doctor
