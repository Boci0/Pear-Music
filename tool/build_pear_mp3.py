"""Build the ARM64 Pear adapter against the bundled libmpv, using its exact FFmpeg headers."""
import hashlib
import sys
from pathlib import Path
import subprocess
import tarfile
import urllib.request
import zipfile

APP = Path(__file__).resolve().parents[1] / 'app'
DIR = APP / 'build/lab-ffmpeg'
LIB = 'lib/arm64-v8a/libmpv.so'
HASH = '57be87c22d9b49c112b6d24bc67d42508660e6b718b3db89c44e47e289137082'

def compile_mp3(sdk):
    DIR.mkdir(exist_ok=True, parents=True)
    headers = DIR / 'ffmpeg-6.0.tar.xz'
    if not headers.exists():
        urllib.request.urlretrieve('https://ffmpeg.org/releases/ffmpeg-6.0.tar.xz',headers)
    if hashlib.sha256(headers.read_bytes()).hexdigest() != HASH:
        raise RuntimeError('FFmpeg header archive checksum mismatch')
    with tarfile.open(headers) as tar:
        tar.extractall(DIR,members=[f for f in tar if f.isfile() and f.name.endswith('.h')
            and f.name.startswith(('ffmpeg-6.0/libavcodec/', 'ffmpeg-6.0/libavutil/'))],filter='data')
    include = DIR / 'ffmpeg-6.0'
    (include/'libavutil/avconfig.h').write_text('#define AV_HAVE_BIGENDIAN 0\n#define AV_HAVE_FAST_UNALIGNED 1\n')
    lib = DIR/'libmpv.so'
    jar = APP/'build/media_kit_libs_android_video/output/default-arm64-v8a.jar'
    with zipfile.ZipFile(jar) as z:
        lib.write_bytes(z.read(LIB))
    hosts = {'win32':'windows-x86_64', 'linux':'linux-x86_64', 'darwin':'darwin-x86_64'}
    ndk = sdk/'ndk/28.2.13676358/toolchains/llvm/prebuilt'/hosts[sys.platform]/'bin'
    dst=DIR/'production/arm64-v8a/libpearmp3.so'
    dst.parent.mkdir(exist_ok=True,parents=True)
    subprocess.run([ndk/('clang.exe' if sys.platform=='win32' else 'clang'),'--target=aarch64-linux-android24','-O3','-fPIC','-shared',
                    '-Wl,-z,max-page-size=16384','-Wl,--no-undefined','-Wl,-soname,libpearmp3.so',
                    '-I',include,APP/'third_party/just_audio_android/src/main/pear_mp3.c',
                    lib,'-lm','-o',dst],check=True)
    print(dst)

if __name__=='__main__':
    compile_mp3(Path(sys.argv[1]))
