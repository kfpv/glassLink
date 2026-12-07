#!/usr/bin/env python3
"""Create a small automatic-signing project to obtain Apple's development profile."""
from pathlib import Path
import plistlib
root=Path(__file__).resolve().parents[2]
destination=root/'build/signing'
(destination/'Signing.xcodeproj').mkdir(parents=True,exist_ok=True)
(destination/'main.m').write_text('int main(void) { return 0; }\n')
(destination/'app.entitlements').write_bytes(plistlib.dumps({'com.apple.developer.system-extension.install':True}))
text='''// !$*UTF8*$!
{ archiveVersion = 1; classes = {}; objectVersion = 56; objects = {
 A10000000000000000000001 = {isa = PBXProject; buildConfigurationList = A10000000000000000000002; compatibilityVersion = "Xcode 14.0"; developmentRegion = en; hasScannedForEncodings = 0; knownRegions = (en,Base); mainGroup = A10000000000000000000003; productRefGroup = A10000000000000000000004; projectDirPath = ""; projectRoot = ""; targets = (A10000000000000000000005); };
 A10000000000000000000002 = {isa=XCConfigurationList; buildConfigurations=(A10000000000000000000006); defaultConfigurationIsVisible=0; defaultConfigurationName=Debug;};
 A10000000000000000000003 = {isa=PBXGroup; children=(A10000000000000000000007,A10000000000000000000004); sourceTree="<group>";};
 A10000000000000000000004 = {isa=PBXGroup; children=(A10000000000000000000008); name=Products; sourceTree="<group>";};
 A10000000000000000000005 = {isa=PBXNativeTarget; buildConfigurationList=A10000000000000000000009; buildPhases=(A1000000000000000000000A); buildRules=(); dependencies=(); name=Signing; productName=Signing; productReference=A10000000000000000000008; productType="com.apple.product-type.application";};
 A10000000000000000000006 = {isa=XCBuildConfiguration; buildSettings={SDKROOT=macosx; MACOSX_DEPLOYMENT_TARGET=13.0;}; name=Debug;};
 A10000000000000000000007 = {isa=PBXFileReference; lastKnownFileType=sourcecode.c.objc; path=main.m; sourceTree="<group>";};
 A10000000000000000000008 = {isa=PBXFileReference; explicitFileType=wrapper.application; includeInIndex=0; path=Signing.app; sourceTree=BUILT_PRODUCTS_DIR;};
 A10000000000000000000009 = {isa=XCConfigurationList; buildConfigurations=(A1000000000000000000000B); defaultConfigurationIsVisible=0; defaultConfigurationName=Debug;};
 A1000000000000000000000A = {isa=PBXSourcesBuildPhase; buildActionMask=2147483647; files=(A1000000000000000000000C); runOnlyForDeploymentPostprocessing=0;};
 A1000000000000000000000B = {isa=XCBuildConfiguration; buildSettings={CODE_SIGN_STYLE=Automatic; CODE_SIGN_ENTITLEMENTS=app.entitlements; GENERATE_INFOPLIST_FILE=YES; PRODUCT_BUNDLE_IDENTIFIER=dev.kfpv.glasslink.app; PRODUCT_NAME="$(TARGET_NAME)";}; name=Debug;};
 A1000000000000000000000C = {isa=PBXBuildFile; fileRef=A10000000000000000000007;};
}; rootObject=A10000000000000000000001; }
'''
(destination/'Signing.xcodeproj/project.pbxproj').write_text(text)
print(destination/'Signing.xcodeproj')
print("Open the project in Xcode and choose your development team under Signing & Capabilities.")
