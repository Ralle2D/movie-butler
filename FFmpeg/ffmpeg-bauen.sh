#!/bin/zsh
# Baut ffmpeg und ffprobe für Movie Butler: Apple-Chip, ab macOS 14, ohne Homebrew-Bibliotheken.
# Aufruf: ./ffmpeg-bauen.sh <Ordner mit den Quellpaketen> <Arbeitsordner ohne Leerzeichen>
# Ergebnis: <Arbeitsordner>/bin/ffmpeg und ffprobe
set -e
DL=${1:A}; W=${2:A}; J=${JOBS:-8}
[[ "$W" == *" "* ]] && { echo "Arbeitsordner darf keine Leerzeichen enthalten"; exit 1; }
export MACOSX_DEPLOYMENT_TARGET=14.0 PATH=/usr/bin:/bin:/usr/sbin:/sbin
PKG=$(ls /opt/homebrew/bin/pkg-config /usr/local/bin/pkg-config 2>/dev/null | head -1 || true)
[ -n "$PKG" ] || { echo "pkg-config fehlt"; exit 1; }
export PKG_CONFIG_LIBDIR="$W/inst/lib/pkgconfig" PYTHONDONTWRITEBYTECODE=1
# NUR_FFMPEG=1: fertige x264 und dav1d weiterverwenden
if [ -z "$NUR_FFMPEG" ]; then
rm -rf "$W/b" "$W/inst" "$W/bin"; mkdir -p "$W/b" "$W/inst" "$W/bin" "$W/tools"
for n in ffmpeg-8.1.2.tar.xz dav1d-1.5.3.tar.xz x264-r3222-b35605ac.tar.gz meson-1.9.1.tar.gz ninja-1.13.1.tar.gz; do
  d="$W/b/${n%%-*}"; mkdir -p "$d"; tar xf "$DL/$n" -C "$d" --strip-components 1
done
ln -sf "$PKG" "$W/tools/pkg-config"
MAP="-ffile-prefix-map=$W/b=."

# Das Quellpaket enthält kein git, deshalb die Versionsnummer von Hand eintragen (nur Anzeige)
sed -i '' 's/^version=""$/version=" r3222 b35605a"/' "$W/b/x264/version.sh"
( cd "$W/b/x264"
  ./configure --prefix="$W/inst" --enable-static --disable-cli --disable-lsmash --disable-swscale --disable-ffms \
    --enable-strip --extra-cflags="$MAP" && make -j$J && make install-lib-static ) > "$W/x264.log" 2>&1 & X=$!
( cd "$W/b/ninja" && python3 configure.py --bootstrap && cd "$W/b/dav1d" && export NINJA="$W/b/ninja/ninja" &&
  python3 "$W/b/meson/meson.py" setup build --prefix="$W/inst" --libdir=lib --buildtype=release --default-library=static \
    -Denable_tools=false -Denable_tests=false -Dc_args="$MAP" && "$NINJA" -C build install ) > "$W/dav1d.log" 2>&1 & D=$!
wait $X || { echo "x264 fehlgeschlagen"; tail -15 "$W/x264.log"; exit 1; }
wait $D || { echo "dav1d fehlgeschlagen"; tail -15 "$W/dav1d.log"; exit 1; }
echo "x264 und dav1d fertig"
fi
export PATH="$W/tools:$PATH"

# Alle eingebauten Decoder, Demuxer, Parser und Filter bleiben an; Encoder und Muxer nur, was die App braucht
cd "$W/b/ffmpeg"
./configure --prefix=/opt/movie-butler --cc=clang --disable-shared --enable-static --pkg-config-flags=--static \
  --disable-autodetect --disable-network --disable-doc --disable-debug --disable-ffplay \
  --enable-gpl --enable-libx264 --enable-libdav1d --enable-videotoolbox --enable-audiotoolbox \
  --enable-zlib --enable-bzlib --enable-iconv --extra-libs=-liconv \
  --disable-indevs --enable-indev=lavfi --disable-outdevs \
  --disable-encoders --enable-encoder=libx264,aac_at,png,pcm_f32le,pcm_s16le,pcm_s24le,wrapped_avframe,rawvideo \
  --disable-muxers --enable-muxer=mp4,mov,wav,null,image2,image2pipe,pcm_f32le,framemd5,md5,rawvideo \
  > "$W/configure.log" 2>&1 || { echo "configure fehlgeschlagen"; tail -15 "$W/configure.log"; exit 1; }
make -j$J > "$W/make.log" 2>&1 || { echo "make fehlgeschlagen"; grep -n "error" "$W/make.log" | head; exit 1; }
cp ffmpeg ffprobe "$W/bin/"; strip -S -x "$W/bin/ffmpeg" "$W/bin/ffprobe"; codesign --force --sign - "$W/bin/ffmpeg" "$W/bin/ffprobe"
echo "Fertig: $W/bin"
