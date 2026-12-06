#import "EeveeMiniPlayerResume.h"

@interface SPTResumeOptions : NSObject
- (instancetype)initWithFeatureIdentifier:(NSString *)featureIdentifier
                          systemInitiated:(BOOL)systemInitiated;
@end

@protocol EeveeNativeResumePlayer
- (NSString * _Nullable)featureIdentifier;
- (id _Nullable)resume:(SPTResumeOptions *)options;
@end

BOOL EeveeCanRequestNativeResume(NSObject *player) {
    Class playerClass = NSClassFromString(@"SPTEsperantoPlayer");
    Class optionsClass = NSClassFromString(@"SPTResumeOptions");
    return playerClass && [player isKindOfClass:playerClass]
        && [player respondsToSelector:@selector(resume:)]
        && [player respondsToSelector:@selector(featureIdentifier)]
        && [optionsClass instancesRespondToSelector:@selector(initWithFeatureIdentifier:systemInitiated:)];
}

BOOL EeveeRequestNativeResume(NSObject *player) {
    if (!EeveeCanRequestNativeResume(player)) {
        return NO;
    }

    id<EeveeNativeResumePlayer> nativePlayer = (id<EeveeNativeResumePlayer>)player;
    NSString *featureIdentifier = [nativePlayer featureIdentifier];
    if (![featureIdentifier isKindOfClass:NSString.class] || featureIdentifier.length == 0) {
        featureIdentifier = @"now-playing-bar";
    }

    Class optionsClass = NSClassFromString(@"SPTResumeOptions");
    SPTResumeOptions *options = [(SPTResumeOptions *)[optionsClass alloc]
        initWithFeatureIdentifier:featureIdentifier systemInitiated:NO];
    if (!options) {
        return NO;
    }
    return [nativePlayer resume:options] != nil;
}
