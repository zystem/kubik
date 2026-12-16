# The build image of the fuzz targets (ClusterFuzzLite): clang with libFuzzer from
# the OSS-Fuzz base image (pinned by digest), and Nim 2.4.0 downloaded and checked
# against its SHA-256 by tools/ci.py.
FROM gcr.io/oss-fuzz-base/base-builder@sha256:5c9ca0aedf9137c79c36219a47904393c3a0dcfd9ac3ae0d6cefd47a69ce482b
COPY . $SRC/kubik
COPY .clusterfuzzlite/build.sh $SRC/build.sh
WORKDIR $SRC/kubik
RUN python3 -I tools/fuzz.py --install-nim /opt/nim --install-only
ENV NIM=/opt/nim/nim-2.4.0/bin/nim
