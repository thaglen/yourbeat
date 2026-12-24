#import <AVFoundation/AVFoundation.h>

/// Starts a player node. AVAudioPlayerNode raises an Objective-C exception, which Swift can't catch and which
/// closes the app, if iOS stopped the engine a moment earlier (the route or category changed). Returns NO instead.
BOOL YBPlay(AVAudioPlayerNode * _Nonnull node, AVAudioTime * _Nullable when);
