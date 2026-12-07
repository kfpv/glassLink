// Read-only native warmth metadata. All callers serialize access off capture/render queues.
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <math.h>
@interface NSObject (IMLNativeColorRead)
- (BOOL)activateWithError:(NSError **)error;
- (id)newDisplayClientForID:(unsigned long long)display withError:(NSError **)error;
- (id)copyPropertyForKey:(NSString *)key error:(NSError **)error;
@end
static BOOL signature(id object,SEL selector,const char *result,const char *arguments) {
 NSMethodSignature *s=[object methodSignatureForSelector:selector];if(!s||s.numberOfArguments!=strlen(arguments)+2||strchr(result,s.methodReturnType[0])==NULL)return NO;
 for(NSUInteger i=0;i<strlen(arguments);i++)if([s getArgumentTypeAtIndex:i+2][0]!=arguments[i])return NO;return YES;
}
NSDictionary *IMLNativeColorAdaptation(void) {@autoreleasepool{
 static id client,displayClient;static CGDirectDisplayID previous;
 static void *framework;static dispatch_once_t once;
 dispatch_once(&once,^{framework=dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness",RTLD_LAZY);});
 if(!framework)return @{@"available":@NO,@"reason":@"Native color service unavailable"};
 CGDirectDisplayID ids[32],builtin=0;uint32_t count=0;
 if(CGGetOnlineDisplayList(32,ids,&count)==kCGErrorSuccess)for(uint32_t i=0;i<count;i++)if(CGDisplayIsBuiltin(ids[i])){builtin=ids[i];break;}
 if(!builtin)return @{@"available":@NO,@"reason":@"MacBook display unavailable"};
 NSError *error=nil;
 if(!client){id c=[NSClassFromString(@"CBClient") new];if(!signature(c,@selector(activateWithError:),"Bc","^")||!signature(c,@selector(newDisplayClientForID:withError:),"@","Q^")||![c activateWithError:&error])return @{@"available":@NO,@"reason":@"Native color client unavailable"};client=c;}
 if(!displayClient||builtin!=previous){displayClient=[client newDisplayClientForID:builtin withError:&error];previous=builtin;}
 if(!signature(displayClient,@selector(copyPropertyForKey:error:),"@","@^"))return @{@"available":@NO,@"reason":@"Native color status unavailable"};
 id status=[displayClient copyPropertyForKey:@"StatusInfo" error:&error];
 if(![status isKindOfClass:NSDictionary.class])return @{@"available":@NO,@"reason":@"Native color status unavailable"};
 id modules=status[@"ColorModule"];id color=[modules isKindOfClass:NSDictionary.class]?modules[@"ColorModule"]:nil;
 id ramp=[color isKindOfClass:NSDictionary.class]?color[@"ColorRamp"]:nil;
 if(![ramp isKindOfClass:NSDictionary.class])return @{@"available":@NO,@"reason":@"Native color ramp unavailable"};
 id raw=ramp[@"ColorRampTarget"];NSMutableArray *matrix=[NSMutableArray new];
 if([raw isKindOfClass:NSArray.class])for(id value in raw){if([value isKindOfClass:NSArray.class])[matrix addObjectsFromArray:value];else [matrix addObject:value];}
 else if([raw isKindOfClass:NSData.class]&&[raw length]==9*sizeof(float)){const float *values=[raw bytes];for(int i=0;i<9;i++)[matrix addObject:@(values[i])];}
 if(matrix.count!=9)return @{@"available":@NO,@"reason":@"Native color matrix unavailable"};
 for(id value in matrix)if(![value isKindOfClass:NSNumber.class]||!isfinite([value doubleValue])||fabs([value doubleValue])>4)return @{@"available":@NO,@"reason":@"Invalid native color matrix"};
 NSMutableDictionary *report=[@{@"available":@YES,@"matrix":matrix,@"display":@(builtin),@"read_only":@YES,@"matrix_space":@"linear sRGB, inferred from native white-point agreement"}mutableCopy];
 for(NSString *key in @[@"ColorAdaptationEnabled",@"ColorAdaptationActive",@"ColorAdaptationAvailable",@"ColorAdaptationStrength"])if([color[key]isKindOfClass:NSNumber.class])report[key]=color[key];
 NSDictionary *aggregate = [color[@"CBAggregatedConfig"] isKindOfClass:NSDictionary.class] ? color[@"CBAggregatedConfig"] : nil;
 NSNumber *nightShiftFactor = aggregate[@"BlueLightReductionFactor"] ?: color[@"BlueLightReductionFactor"];
 NSNumber *nightShiftCCT = aggregate[@"BlueLightReductionCCTTargetKey"];
 if ([nightShiftFactor isKindOfClass:NSNumber.class]) report[@"BlueLightReductionFactor"] = nightShiftFactor;
 if ([nightShiftCCT isKindOfClass:NSNumber.class]) report[@"BlueLightReductionCCTTargetKey"] = nightShiftCCT;
 id white=ramp[@"ColorRampWhitePointTarget"];if([white isKindOfClass:NSArray.class]&&[white count]==2)report[@"white_point_target"]=white;
 return report;
}}
