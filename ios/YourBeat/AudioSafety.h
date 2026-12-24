#import <AVFoundation/AVFoundation.h>

/// Starts a player node. AVAudioPlayerNode raises an Objective-C exception, which Swift can't catch and which
/// closes the app, if it has no working connection to the engine (the route or category just changed). Returns NO instead.
BOOL YBPlay(AVAudioPlayerNode * _Nonnull node, AVAudioTime * _Nullable when);
