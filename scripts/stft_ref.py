"""numpy STFT/iSTFT matching torch.stft(center=True, reflect, periodic Hann). Reference for the Swift code."""
import numpy as np


def stft(x, n_fft, hop):
    """x: (L,) -> (F, T) complex, like torch.stft(center=True, reflect, hann periodic)."""
    win = np.hanning(n_fft + 1)[:-1]
    pad = n_fft // 2
    xp = np.pad(x, (pad, pad), mode="reflect")
    T = 1 + (len(xp) - n_fft) // hop
    frames = np.stack([xp[t * hop:t * hop + n_fft] * win for t in range(T)], axis=1)
    return np.fft.rfft(frames, axis=0)


def istft(X, n_fft, hop, length):
    win = np.hanning(n_fft + 1)[:-1]
    T = X.shape[1]
    frames = np.fft.irfft(X, n=n_fft, axis=0) * win[:, None]
    out = np.zeros(n_fft + hop * (T - 1))
    wsum = np.zeros_like(out)
    for t in range(T):
        out[t * hop:t * hop + n_fft] += frames[:, t]
        wsum[t * hop:t * hop + n_fft] += win ** 2
    pad = n_fft // 2
    out = out[pad:pad + length]
    wsum = wsum[pad:pad + length]
    return out / np.where(wsum > 1e-11, wsum, 1.0)


def rss_mb():
    with open("/proc/self/statm") as f:
        return int(f.read().split()[1]) * os.sysconf("SC_PAGE_SIZE") / 1e6


def peak_mb():
    return resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 1024
