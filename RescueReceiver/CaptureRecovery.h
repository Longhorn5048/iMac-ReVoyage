#ifndef REVOYAGE_CAPTURE_RECOVERY_H
#define REVOYAGE_CAPTURE_RECOVERY_H

/* Missing HDMI during negotiation is normal. Give UVC time to lock before
 * reopening it; repeated stopRunning calls can themselves prevent locking. */
struct rv_capture_recovery { double retry_seconds; };
static inline double rv_capture_retry_delay(const struct rv_capture_recovery *s) {
    return s->retry_seconds > 0 ? s->retry_seconds : 30;
}
static inline int rv_capture_should_restart(const struct rv_capture_recovery *s,
    double now, double started, double last_frame, int sender_sleeping) {
    if (sender_sleeping || now < started || now - started < rv_capture_retry_delay(s)) return 0;
    return last_frame <= 0 || (now >= last_frame && now - last_frame >= rv_capture_retry_delay(s));
}
static inline void rv_capture_retried(struct rv_capture_recovery *s) {
    double delay = rv_capture_retry_delay(s) * 2;
    s->retry_seconds = delay > 120 ? 120 : delay;
}
static inline void rv_capture_recovered(struct rv_capture_recovery *s) { s->retry_seconds = 0; }
#endif
