# The build image of the fuzz targets (ClusterFuzzLite): clang with libFuzzer from
# the OSS-Fuzz base image (pinned by digest), and Nim 2.4.0 copied from the mirror of the
# upstream Nim image (pinned by digest; the same files as the archive of nim-lang.org, so
# there is no download from that site). Keep the digest the same as NIM_IMAGE in tools/ci.py.
FROM gcr.io/oss-fuzz-base/base-builder@sha256:2c4bb830ab74f9ade2249dbd79755d9fe9558f3f8c384b61b78bfc3f63561349
COPY . $SRC/kubik
COPY .clusterfuzzlite/build.sh $SRC/build.sh
WORKDIR $SRC/kubik
COPY --from=ghcr.io/zystem/nim-upstream:2.4.0@sha256:90010b41fe07ef09c9f489062cf04e5b7cbbeeafb03d90058588deab46f2798c /opt/nim /opt/nim/nim-2.4.0
RUN python3 -I tools/fuzz.py --nim /opt/nim/nim-2.4.0/bin/nim --install-only
ENV NIM=/opt/nim/nim-2.4.0/bin/nim
