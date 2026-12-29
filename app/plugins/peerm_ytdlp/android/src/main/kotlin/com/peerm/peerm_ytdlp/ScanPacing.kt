package com.peerm.peerm_ytdlp

// Offline analysis only. Leave enough time to drain the codec within the
// existing 120s timeout, even for a 20-minute scan.
internal fun scanSpeed(interactive: Boolean, durationUs: Long?): Long {
    if (interactive || durationUs == null || durationUs <= 0) return 12L
    val budgetUs = 100_000_000L
    return (1L + (durationUs - 1L) / budgetUs).coerceIn(4L, 12L)
}
