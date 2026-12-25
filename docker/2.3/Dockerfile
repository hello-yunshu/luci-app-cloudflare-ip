FROM alpine:3.20 AS ucode-builder
ARG UCODE_COMMIT=be92ebd706339fd4a848b88ee516b1ac4eb62ef8
RUN apk add --no-cache build-base cmake git json-c-dev linux-headers \
    && git clone --quiet https://github.com/jow-/ucode.git /tmp/ucode \
    && git -C /tmp/ucode checkout --quiet --detach "$UCODE_COMMIT" \
    && test "$(git -C /tmp/ucode rev-parse HEAD)" = "$UCODE_COMMIT" \
    && cmake -S /tmp/ucode -B /tmp/ucode-build \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_INSTALL_PREFIX=/opt/ucode \
      -DDIGEST_SUPPORT=OFF \
      -DZLIB_SUPPORT=OFF \
      -DRESOLV_SUPPORT=OFF \
      -DUBUS_SUPPORT=OFF \
      -DUCI_SUPPORT=OFF \
      -DUNIT_TESTING=OFF \
    && cmake --build /tmp/ucode-build --parallel 2 \
    && cmake --install /tmp/ucode-build \
    && mv /opt/ucode/bin/ucode /opt/ucode/bin/ucode.real \
    && printf '%s\n' '#!/bin/sh' 'export POSIXLY_CORRECT=1' 'exec /opt/ucode/bin/ucode.real "$@"' > /opt/ucode/bin/ucode \
    && chmod +x /opt/ucode/bin/ucode

FROM alpine:3.20

RUN apk add --no-cache bash coreutils python3 curl json-c

COPY --from=ucode-builder /opt/ucode /opt/ucode
ENV PATH="/opt/ucode/bin:${PATH}" \
    LD_LIBRARY_PATH="/opt/ucode/lib"

WORKDIR /workspace/repo
ENTRYPOINT ["bash"]
