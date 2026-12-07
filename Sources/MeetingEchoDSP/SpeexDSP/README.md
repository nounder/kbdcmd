# SpeexDSP 1.2.1

This directory contains the echo cancellation, preprocessing, and FFT sources from the [Xiph.Org SpeexDSP 1.2.1 release](https://downloads.xiph.org/releases/speex/speexdsp-1.2.1.tar.gz). The archive SHA-256 is `8c777343e4a6399569c72abc38a95b24db56882c83dbdb6c6424a5f4aeb54d3d`.

The sources build as floating-point code with the bundled smallft FFT. The include order in `pseudofloat.h` loads the platform math constants before SpeexDSP’s fallbacks. See [COPYING](COPYING) for the license.
