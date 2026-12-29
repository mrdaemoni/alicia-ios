"""Temporary XCUITest target for the real app; no changes to its project file."""
import json, os, pathlib, plistlib, shutil, subprocess, tempfile
import xml.etree.ElementTree as ET
root = pathlib.Path(__file__).resolve().parents[1]
work = pathlib.Path(tempfile.mkdtemp(prefix='alicia-context-ui-'))
print(work, flush=True)
project = work / 'Alicia.xcodeproj'
shutil.copytree(root / 'Alicia.xcodeproj', project)
for folder in ('Alicia','AliciaWidgets','Shared'):
    (work / folder).symlink_to(root / folder, target_is_directory=True)
for source in root.glob('*.plist'):
    (work / source.name).symlink_to(source)
p = json.loads(subprocess.check_output(['plutil','-convert','json','-o','-',str(project/'project.pbxproj')]))
o=p['objects']; r=o[p['rootObject']]
def add(suffix, value):
    key='CC00000000000000000000'+suffix
    o[key]=value
    return key
ref=add('01',dict(isa='PBXFileReference',explicitFileType='wrapper.cfbundle',path='ContextUITests.xctest',sourceTree='BUILT_PRODUCTS_DIR'))
group=add('02',dict(isa='PBXFileSystemSynchronizedRootGroup',explicitFileTypes={},explicitFolders=[],path='ContextUITests',sourceTree='<group>'))
sources=add('03',dict(isa='PBXSourcesBuildPhase',buildActionMask='2147483647',files=[],runOnlyForDeploymentPostprocessing='0'))
frameworks=add('04',dict(isa='PBXFrameworksBuildPhase',buildActionMask='2147483647',files=[],runOnlyForDeploymentPostprocessing='0'))
configs=[]
for index, name in enumerate(('Debug','Release')):
    configs.append(add('0'+str(5+index),dict(isa='XCBuildConfiguration',name=name,buildSettings=dict(
        CODE_SIGN_STYLE='Automatic',GENERATE_INFOPLIST_FILE='YES',IPHONEOS_DEPLOYMENT_TARGET='18.0',
        PRODUCT_BUNDLE_IDENTIFIER='com.myalicia.contextuitests',PRODUCT_NAME='$(TARGET_NAME)',
        SWIFT_VERSION='5.0',TARGETED_DEVICE_FAMILY='1,2',TEST_TARGET_NAME='Alicia',SDKROOT='iphoneos'))))
configlist=add('07',dict(isa='XCConfigurationList',buildConfigurations=configs,defaultConfigurationIsVisible='0',defaultConfigurationName='Release'))
proxy=add('08',dict(isa='PBXContainerItemProxy',containerPortal=p['rootObject'],proxyType='1',remoteGlobalIDString='AA0000000000000000000006',remoteInfo='Alicia'))
dep=add('09',dict(isa='PBXTargetDependency',target='AA0000000000000000000006',targetProxy=proxy))
target=add('10',dict(isa='PBXNativeTarget',name='ContextUITests',productName='ContextUITests',productType='com.apple.product-type.bundle.ui-testing',
    productReference=ref,buildConfigurationList=configlist,buildPhases=[sources,frameworks],buildRules=[],dependencies=[dep],fileSystemSynchronizedGroups=[group]))
r['targets'].append(target);o[r['mainGroup']]['children'].append(group);o[r['productRefGroup']]['children'].append(ref)
(project/'project.pbxproj').write_bytes(plistlib.dumps(p))
scheme=project/'xcshareddata/xcschemes/Alicia.xcscheme';tree=ET.parse(scheme)
refattrs=dict(BuildableIdentifier='primary',BlueprintIdentifier=target,BuildableName='ContextUITests.xctest',BlueprintName='ContextUITests',ReferencedContainer='container:Alicia.xcodeproj')
entry=ET.SubElement(tree.find('.//BuildActionEntries'),'BuildActionEntry',dict(buildForTesting='YES',buildForRunning='NO',buildForProfiling='NO',buildForArchiving='NO',buildForAnalyzing='NO'))
ET.SubElement(entry,'BuildableReference',refattrs)
test=ET.SubElement(tree.find('.//Testables'),'TestableReference',dict(skipped='NO'));ET.SubElement(test,'BuildableReference',refattrs)
tree.write(scheme,encoding='utf-8',xml_declaration=True)
(work/'ContextUITests').mkdir()
(work/'ContextUITests/ContextUITests.swift').write_text(r'''
import XCTest
final class ReadingIntakeUITests:XCTestCase {
 func reveal(_ e:XCUIElement,_ app:XCUIApplication) {
  for _ in 0..<10 { if e.exists && e.isHittable && e.frame.maxY < app.frame.maxY-40 {return};app.swipeUp() }
 }
 func capture(_ name:String,_ app:XCUIApplication) {
  let item=XCTAttachment(screenshot:app.screenshot());item.name=name;item.lifetime = .keepAlways;add(item)
 }
 func open(_ extra:[String]=[]) -> XCUIApplication {
  continueAfterFailure=false
  let app=XCUIApplication();app.launchArguments=["--reading-intake-preview","--tab","us"]+extra;app.launch()
  let composer=app.buttons["dialogue.composer"];XCTAssertTrue(composer.waitForExistence(timeout:20));composer.tap()
  let add=app.buttons["conversation.addReading"];XCTAssertTrue(add.waitForExistence(timeout:10));add.tap()
  XCTAssertTrue(app.textFields["reading.title"].waitForExistence(timeout:10));return app
 }
 func fill(_ app:XCUIApplication) {
  let title=app.textFields["reading.title"];title.tap();title.typeText("Preview reading about attention")
  let question=app.descendants(matching:.any)["reading.question"];question.tap();question.typeText("How should this shape our daily messages?")
  let text=app.textViews["reading.text"];reveal(text,app);text.tap();text.typeText("An original first paragraph.\n\nA different final paragraph.")
  app.buttons["Done writing"].tap()
 }
 func testPasteSaveCompletePassAndOriginal() {
  let app=open();fill(app);capture("reading-draft",app)
  let send=app.buttons["reading.submit"];reveal(send,app);XCTAssertTrue(send.isEnabled);send.tap()
  let answer=app.staticTexts["reading.answer"];XCTAssertTrue(answer.waitForExistence(timeout:25));capture("reading-full-pass",app)
  let original=app.buttons["reading.original"];reveal(original,app);original.tap()
  let source=app.staticTexts["reading.source"];XCTAssertTrue(source.waitForExistence(timeout:10));XCTAssertTrue(source.label.contains("different final paragraph"));capture("reading-original",app)
 }
 func testLostSaveResponseKeepsTheExactDraftForRetry() {
  let app=open(["--reading-intake-fail-once"]);fill(app)
  let send=app.buttons["reading.submit"];reveal(send,app);send.tap()
  XCTAssertTrue(app.buttons["Retry this reading"].waitForExistence(timeout:10))
  XCTAssertEqual(app.textFields["reading.title"].value as? String,"Preview reading about attention")
  capture("reading-uncertain-save",app)
  app.buttons["Retry this reading"].tap()
  XCTAssertTrue(app.staticTexts["reading.answer"].waitForExistence(timeout:25))
 }
 func testClosingRetainsTheDraft() {
  let app=open();let title=app.textFields["reading.title"];title.tap();title.typeText("A retained draft")
  app.buttons["Done writing"].tap();app.buttons["reading.close"].tap()
  app.buttons["conversation.addReading"].tap()
  XCTAssertEqual(app.textFields["reading.title"].value as? String,"A retained draft")
 }
}
''')

env=dict(os.environ,DEVELOPER_DIR='/Applications/Xcode.app/Contents/Developer')
result=pathlib.Path(os.environ.get('ALICIA_TEST_EVIDENCE_DIR',str(work)))/('reading-intake-ui-'+work.name+'.xcresult')
only_build=os.environ.get('ALICIA_UI_BUILD_ONLY')=='1'
destination='generic/platform=iOS Simulator' if only_build else 'platform=iOS Simulator,name=iPhone 17'
action='build-for-testing' if only_build else 'test'
subprocess.run(['xcodebuild','-project',str(project),'-scheme','Alicia','-destination',destination,'-derivedDataPath',str(work/'DerivedData'),'-resultBundlePath',str(result),'-parallel-testing-enabled','NO','CODE_SIGNING_ALLOWED=NO',action],env=env,check=True,timeout=900)
