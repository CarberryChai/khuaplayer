#ifndef KhuaMobile_Bridging_Header_h
#define KhuaMobile_Bridging_Header_h

#import "SPDisplayEnvironment.h"
#import "SPIOSDisplayEnvironment.h"
#import "SPMediaSource.h"
#import "SPPlayerCore.h"
#import "SPSmb2ClientBridge.h"

#ifdef __cplusplus
extern "C" {
#endif

void SPPrewarmMetalDevice(void);
void SPPrewarmVideoDecoders(void);

#ifdef __cplusplus
}
#endif

#endif
