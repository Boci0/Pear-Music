#ifndef FFT_PROCESSOR_H_
#define FFT_PROCESSOR_H_

#include <vector>
#include <complex>
#include <utility>

// Simple FFT processor (radix-2 iterative). No external deps.
class FFTProcessor
{
public:
    // window_size must be power of two (e.g., 1024, 2048, 4096)
    explicit FFTProcessor(int window_size = 2048, int output_bins = 64);

    // push interleaved stereo floats (L,R,L,R,...). This mixes to mono internally.
    void PushSamples(const float *samples, int sampleCount);

    // returns true if a window is ready (and grabs magnitudes into outBins)
    bool GetBins(std::vector<double> &outBins);

    // set smoothing factor 0..1 (0=no smoothing, 0.8 heavy)
    void SetSmoothing(double alpha);

private:
    int windowSize_;
    int outBinsCount_;
    double smoothingAlpha_;

    std::vector<float> ringBuffer_;
    int ringPos_;
    // One capture thread owns this workspace for the life of the stream.
    std::vector<float> hann_;
    std::vector<std::complex<double>> data_, roots_;
    std::vector<double> mags_;
    std::vector<std::pair<int, int>> bands_;

    // Slow-decaying loudest bin seen recently. Bands are measured against this
    // instead of each frame's own maximum (which pinned the loudest bin at 1.0
    // every frame and flattened the visualizer: no pulse on a beat, a quiet
    // passage as full as a loud one).
    double peakRef_ = 0.0;

    // internal
    void computeFFT(std::vector<double> &magOut);
};

#endif // FFT_PROCESSOR_H_
