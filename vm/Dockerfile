FROM alpine:3.23 AS guest
RUN apk add --no-cache docker-engine docker-cli iproute2 tcpdump util-linux kmod cpio
# Containerlab 0.79 checks for legacy ip_tables, absent from Alpine 3.23's kernel.
RUN echo https://dl-cdn.alpinelinux.org/alpine/v3.22/main >/tmp/kernel-repo && \
    apk fetch --repositories-file /tmp/kernel-repo --no-cache linux-lts && \
    tar -xzf linux-lts-*.apk -C / boot lib/modules && rm linux-lts-*.apk && \
    grep '^CONFIG_IPV6_SEG6_LWTUNNEL=y' /boot/config-* && \
    find /lib/modules -name 'ip_tables.ko*' | grep ip_tables && \
    depmod "$(basename /lib/modules/*)"
COPY --from=ghcr.io/srl-labs/clab:latest /usr/bin/containerlab /usr/bin/containerlab
RUN apk add --no-cache python3 iperf3
RUN ln -s containerlab /usr/bin/clab && \
    find . -xdev ! -path './boot*' ! -path './proc*' ! -path './dev*' ! -path './sys*' \
    | cpio -o -H newc > /boot/base.cpio

FROM alpine:3.23
RUN apk add --no-cache qemu-system-x86_64 socat cpio
COPY --from=guest /boot/vmlinuz-lts /boot/base.cpio /boot/
COPY boot.sh control.sh /usr/local/bin/
RUN mkdir -p /input/lab && dos2unix /usr/local/bin/*.sh
ENTRYPOINT ["sh", "/usr/local/bin/boot.sh"]
