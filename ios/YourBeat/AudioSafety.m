#import "AudioSafety.h"

BOOL YBPlay(AVAudioPlayerNode *node, AVAudioTime *when) {
    @try {
        [node playAtTime:when];
        return YES;
    } @catch (NSException *e) {
        NSLog(@"player: couldn't start a track: %@", e.reason);
        return NO;
    }
}
