// Synchronous SDK calls can dispatch callbacks into other contexts. Do not
// hold this depth across an asynchronous suspension.
int sdkCallDepth = 0;

T inSdkCall<T>(T Function() call) {
  ++sdkCallDepth;
  try {
    return call();
  } finally {
    --sdkCallDepth;
  }
}
