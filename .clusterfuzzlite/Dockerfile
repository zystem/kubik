# The build image of the fuzz targets (ClusterFuzzLite): clang with libFuzzer from
# the OSS-Fuzz base image (pinned by digest), and Nim 2.4.4 copied from the mirror of the
# upstream Nim image (pinned by digest; the same files as the archive of nim-lang.org, so
# there is no download from that site). tools/ci.py reads this line (NIM_IMAGE): the image is written only here.
FROM gcr.io/oss-fuzz-base/base-builder@sha256:08dbf6ba37fc7079a554546bf74df8a07e4ebf51365a565ec52e4f237f64b07d
COPY . $SRC/kubik
COPY .clusterfuzzlite/build.sh $SRC/build.sh
WORKDIR $SRC/kubik
COPY --from=ghcr.io/zystem/nim-upstream:2.4.4@sha256:b1a122dab489df93c0d16aaf3875933f756f8241e3e4932296d7727b26b0a127 /opt/nim /opt/nim/nim-2.4.4
RUN python3 -I tools/fuzz.py --nim /opt/nim/nim-2.4.4/bin/nim --install-only
ENV NIM=/opt/nim/nim-2.4.4/bin/nim
