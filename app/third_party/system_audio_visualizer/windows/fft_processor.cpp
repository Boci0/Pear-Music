#define _USE_MATH_DEFINES
#include <cmath>
#include "fft_processor.h"

#include <complex>
#include <algorithm>

using Complex = std::complex<double>;

static bool isPowerOfTwo(int x) { return x > 0 && (x & (x - 1)) == 0; }

// Frames arrive about every 10 ms (one WASAPI packet each), so 0.9977 per frame
// halves the reference in about 3 s: long enough that a beat stands out from
// the bars around it, short enough to follow a song's own loudness changes.
static const double kPeakDecayPerFrame = 0.9977;

// Reference never drops below this (about -48 dBFS for one bin of a Hann
// windowed 2048 point FFT), so silence and noise stay at the floor instead of
// being scaled up to look like music.
static const double kMinReferenceMag = 2.0;

FFTProcessor::FFTProcessor(int window_size, int output_bins)
    : windowSize_(window_size),
      outBinsCount_(output_bins),
      smoothingAlpha_(0.6),
      ringBuffer_(window_size * 2, 0.0f),
      ringPos_(0)
{
    if (!isPowerOfTwo(windowSize_))
    {
        windowSize_ = 2048;
        ringBuffer_.assign(windowSize_ * 2, 0.0f);
    }
    const int half = windowSize_ / 2;
    data_.resize(windowSize_);
    mags_.resize(half);
    hann_.resize(windowSize_);
    for (int i = 0; i < windowSize_; ++i)
        hann_[i] = static_cast<float>(0.5 * (1.0 - cos(2.0 * M_PI * i / (windowSize_ - 1))));
    // Preserve the original phase recurrence, computed once per stage.
    for (int len = 2; len <= windowSize_; len <<= 1)
    {
        const double angle = -2.0 * M_PI / len;
        const Complex step(cos(angle), sin(angle));
        Complex w(1.0, 0.0);
        for (int j = 0; j < len / 2; ++j)
        {
            roots_.push_back(w);
            w *= step;
        }
    }
    for (int b = 0; b < outBinsCount_; ++b)
    {
        const double low = pow((double)half, (double)b / outBinsCount_);
        const double high = pow((double)half, (double)(b + 1) / outBinsCount_);
        bands_.emplace_back(std::max(0, static_cast<int>(floor(low))),
                            std::min(half - 1, static_cast<int>(ceil(high))));
    }
}

void FFTProcessor::SetSmoothing(double alpha)
{
    smoothingAlpha_ = std::clamp(alpha, 0.0, 0.999);
}

void FFTProcessor::PushSamples(const float *samples, int sampleCount)
{
    int bufSize = static_cast<int>(ringBuffer_.size());
    for (int i = 0; i < sampleCount; i++)
    {
        ringBuffer_[ringPos_] = samples[i];
        if (++ringPos_ == bufSize) ringPos_ = 0;
    }
}

bool FFTProcessor::GetBins(std::vector<double> &outBins)
{
    int bufSize = static_cast<int>(ringBuffer_.size());
    if (bufSize < windowSize_)
        return false;

    int idx = (ringPos_ - windowSize_ + bufSize) % bufSize;
    for (int i = 0; i < windowSize_; ++i)
    {
        data_[i] = Complex(ringBuffer_[idx] * hann_[i], 0.0);
        if (++idx == bufSize) idx = 0;
    }
    computeFFT(outBins);
    return true;
}

static void bitReverseSwap(std::vector<Complex> &a)
{
    int n = static_cast<int>(a.size());
    int j = 0;
    for (int i = 0; i < n; ++i)
    {
        if (i < j)
            std::swap(a[i], a[j]);
        int m = n >> 1;
        while (j >= m && m > 0)
        {
            j -= m;
            m >>= 1;
        }
        j += m;
    }
}

void FFTProcessor::computeFFT(std::vector<double> &magOut)
{
    const int N = windowSize_;
    auto &data = data_;
    bitReverseSwap(data);

    for (int len = 2; len <= N; len <<= 1)
    {
        const auto *roots = roots_.data() + (len / 2 - 1);
        for (int i = 0; i < N; i += len)
        {
            int half = len >> 1;
            for (int j = 0; j < half; ++j)
            {
                Complex u = data[i + j];
                Complex v = data[i + j + half] * roots[j];
                data[i + j] = u + v;
                data[i + j + half] = u - v;
            }
        }
    }

    int half = N / 2;
    auto &mags = mags_;
    double maxMag = 1e-12;

    for (int i = 0; i < half; ++i)
    {
        mags[i] = std::abs(data[i]);
        if (mags[i] > maxMag)
            maxMag = mags[i];
    }

    peakRef_ = std::max(maxMag, peakRef_ * kPeakDecayPerFrame);
    const double refMag = std::max(peakRef_, kMinReferenceMag);

    magOut.assign(outBinsCount_, 0.0);

    for (int b = 0; b < outBinsCount_; ++b)
    {
        const auto &band = bands_[b];
        const int ilo = band.first;
        const int ihi = band.second;

        double sum = 0.0;
        int count = std::max(1, ihi - ilo + 1);

        for (int k = ilo; k <= ihi; ++k)
            sum += mags[k];

        double avg = sum / count;
        double val = avg / refMag;

        double scaled = log10(1.0 + 9.0 * val);
        magOut[b] = std::clamp(scaled, 0.0, 1.0);
    }
}
