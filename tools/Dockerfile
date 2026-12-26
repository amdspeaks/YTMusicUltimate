FROM ubuntu:22.04
ENV THEOS=/opt/theos
RUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ca-certificates curl git make perl python3 fakeroot libtinfo5 libxml2 rsync file xz-utils zip unzip g++ libplist-utils \
    && apt-get clean
RUN git init "$THEOS" && cd "$THEOS" && git remote add origin https://github.com/theos/theos.git \
    && git fetch --depth=1 origin 344ee5925df036dbd1312b783ad5a00d153c2445 && git checkout FETCH_HEAD \
    && git submodule update --init --recursive --depth 1
SHELL ["/bin/bash","-o","pipefail","-c"]
RUN mkdir -p "$THEOS/toolchain" && curl -fsSL --retry 3 https://github.com/L1ghtmann/llvm-project/releases/download/test-210562a/iOSToolchain-x86_64.tar.xz | tar -xJ -C "$THEOS/toolchain"
ENV PATH="/opt/theos/toolchain/linux/iphone/bin:${PATH}"
RUN git clone -q -n --depth=1 --filter=tree:0 https://github.com/theos/sdks.git /sdks \
    && cd /sdks && git sparse-checkout set --no-cone iPhoneOS16.5.sdk && git checkout \
    && mkdir -p "$THEOS/sdks" && mv iPhoneOS16.5.sdk "$THEOS/sdks/"
WORKDIR /work
CMD ["bash","-ec","tar -xf - && bash tools/build.sh && cp YTMUltimate.zip /output/"]
