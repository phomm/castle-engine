{
  Copyright 2026 Michalis Kamburelis.

  This file is part of "Castle Game Engine".

  "Castle Game Engine" is free software; see the file COPYING.md,
  included in this distribution, for details about the copyright.

  "Castle Game Engine" is distributed in the hope that it will be useful,
  but WITHOUT ANY WARRANTY; without even the implied warranty of
  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.

  ----------------------------------------------------------------------------
}

{ Automatic tests of dependency package commands in the build tool. }
unit TestToolDependencyPackages;

interface

uses
  Classes, SysUtils, DOM, CastleTester;

type
  TTestToolDependencyPackages = class(TCastleTestCase)
  published
    procedure TestGitRepositoryUrlAnalysis;
    procedure TestGitRepositoryArchiveUrl;
    procedure TestGitAvailability;
    procedure TestDownloadPackageFromLocalRepository;
    procedure TestSeparateToolProjectDirectory;
    procedure TestPackageDataDirectory;
    procedure TestPackageCodeSearchPath;
    procedure TestPackageEditorUnits;
    procedure TestRemovePackageFilesAndManifest;
    procedure TestCommands;
  end;

implementation

uses
  CastleFilesUtils, CastleInternalArchitectures, CastleInternalProcess,
  CastleFindFiles,
  CastleXmlUtils,
  CastleUtils,
  CastleUriUtils, ToolCommonUtils, ToolDependencyPackages, ToolGitDownload,
  ToolPackageConstants, ToolPackageLibrary,
  {$ifdef MSWINDOWS} Windows {$else} BaseUnix {$endif};

const
  FirstPackageId = 'test-package-one';
  SecondPackageId = 'test-package-two';
  GitConfigCountName = 'GIT_CONFIG_COUNT';

procedure SetTestEnvironmentVariable(const Name, Value: String);
begin
  {$ifdef MSWINDOWS}
  if Value = '' then
  begin
    if not Windows.SetEnvironmentVariable(PChar(Name), nil) then
      RaiseLastOSError;
  end else
  if not Windows.SetEnvironmentVariable(PChar(Name), PChar(Value)) then
    RaiseLastOSError;
  {$else}
  if Value = '' then
  begin
    if fpUnsetEnv(PChar(Name)) <> 0 then
      RaiseLastOSError;
  end else
  if fpSetEnv(PChar(Name), PChar(Value), 1) <> 0 then
    RaiseLastOSError;
  {$endif}
end;

procedure ClearReadOnlyAttributesRecursive(const Directory: String);
var
  FileInfos: TFileInfoList;
  FileInfo: TFileInfo;
  I: Integer;
  EntryPath: String;
begin
  FileInfos := FindFilesList(Directory, '*', true, []);
  try
    for I := 0 to FileInfos.Count - 1 do
    begin
      FileInfo := FileInfos[I];
      EntryPath := CombinePaths(Directory, FileInfo.Name);
      if FileInfo.Directory then
        ClearReadOnlyAttributesRecursive(EntryPath)
      else
        FileSetAttr(EntryPath, FileGetAttr(EntryPath) and not faReadOnly);
    end;
  finally FreeAndNil(FileInfos) end;

  FileSetAttr(Directory, FileGetAttr(Directory) and not faReadOnly);
end;

procedure TTestToolDependencyPackages.TestGitRepositoryUrlAnalysis;
var
  Reference: TGitRepositoryReference;
begin
  Reference := AnalyzeGitRepositoryUrl('https://github.com/user/repository/');
  AssertEquals('https://github.com/user/repository', Reference.RepositoryUrl);
  AssertEquals('', Reference.Branch);
  AssertEquals('', Reference.Path);

  Reference := AnalyzeGitRepositoryUrl(
    'https://github.com/user/repository/blob/main/src/component.pas');
  AssertEquals('https://github.com/user/repository', Reference.RepositoryUrl);
  AssertEquals('main', Reference.Branch);
  AssertEquals('src/component.pas', Reference.Path);
  AssertTrue(Reference.IsSingleFile);
  AssertEquals('https://raw.githubusercontent.com/user/repository/main/src/component.pas',
    Reference.RawFileUrl);

  Reference := AnalyzeGitRepositoryUrl(
    'https://github.com/user/repository/src/component.pas');
  AssertEquals('https://github.com/user/repository', Reference.RepositoryUrl);
  AssertEquals('', Reference.Branch);
  AssertEquals('src/component.pas', Reference.Path);

  Reference := AnalyzeGitRepositoryUrl(
    'https://gitlab.com/user/repository/-/blob/master/src/component.pas');
  AssertEquals('https://gitlab.com/user/repository', Reference.RepositoryUrl);
  AssertEquals('master', Reference.Branch);
  AssertEquals('src/component.pas', Reference.Path);
  AssertTrue(Reference.IsSingleFile);
  AssertEquals('https://gitlab.com/user/repository/-/raw/master/src/component.pas',
    Reference.RawFileUrl);

  Reference := AnalyzeGitRepositoryUrl(
    'https://gitlab.com/EugeneLoza/ui-shaker/-/blob/master/uishaker/castleuishaker.pas?ref_type=heads');
  AssertEquals('https://gitlab.com/EugeneLoza/ui-shaker/-/raw/master/uishaker/castleuishaker.pas',
    Reference.RawFileUrl);
end;

procedure TTestToolDependencyPackages.TestGitRepositoryArchiveUrl;
var
  Reference: TGitRepositoryReference;
begin
  Reference := AnalyzeGitRepositoryUrl('https://github.com/user/repository');
  AssertEquals('https://github.com/user/repository/archive/HEAD.zip',
    GitRepositoryArchiveUrl(Reference));

  Reference := AnalyzeGitRepositoryUrl(
    'https://github.com/user/repository/tree/main/src');
  AssertEquals('https://api.github.com/repos/user/repository/zipball/main',
    GitRepositoryArchiveUrl(Reference));

  Reference := AnalyzeGitRepositoryUrl(
    'https://gitlab.com/group/subgroup/repository/-/tree/main/src');
  AssertEquals('https://gitlab.com/api/v4/projects/group%2Fsubgroup%2Frepository/repository/archive.zip?sha=main',
    GitRepositoryArchiveUrl(Reference));

  Reference := AnalyzeGitRepositoryUrl('https://example.com/user/repository');
  try
    GitRepositoryArchiveUrl(Reference);
    Fail('Expected unsupported repository host exception');
  except
    on E: Exception do
      AssertTrue(Pos('please file a request', LowerCase(E.Message)) <> 0);
  end;
end;

procedure TTestToolDependencyPackages.TestGitAvailability;
var
  ProjectDirectory: String;
begin
  if not IsGitInstalled then
    Exit;

  ProjectDirectory := CreateTemporaryDir;
  try
    AssertFalse(CanOperateGitProject(ProjectDirectory));
    ExecuteCommandCheckStatus(ProjectDirectory, 'git', ['init']);
    AssertTrue(CanOperateGitProject(ProjectDirectory));
  finally
    RemoveNonEmptyDir(ProjectDirectory);
  end;
end;

procedure TTestToolDependencyPackages.TestDownloadPackageFromLocalRepository;
const
  TestRepositoryUrl = 'https://github.com/castle-engine-test/integration';
var
  ProjectDirectory, RepositoryDirectory, CodeDirectory, DataDirectory: String;
  GitConfigCount, GitConfigKey, GitConfigValue: String;
  GitConfigKeyName, GitConfigValueName: String;
  PackageInfo: TPackageInfo;
  StagingDirectoriesBefore, StagingDirectoriesAfter: TFileInfoList;
begin
  if not IsGitInstalled then
  begin
    AbortTest;
    Exit;
  end;

  ProjectDirectory := CreateTemporaryDir;
  try
    RepositoryDirectory := CombinePaths(ProjectDirectory, 'repository');
    CheckForceDirectories(RepositoryDirectory);
    CheckForceDirectories(CombinePaths(RepositoryDirectory,
      'src' + PathDelim + 'nested'));
    CheckForceDirectories(CombinePaths(RepositoryDirectory, 'assets'));
    CheckForceDirectories(CombinePaths(RepositoryDirectory, 'tests'));
    CheckForceDirectories(CombinePaths(RepositoryDirectory, 'demo'));
    CheckForceDirectories(CombinePaths(RepositoryDirectory,
      'tools' + PathDelim + 'standalone'));
    StringToFile(FilenameToUriSafe(
      CombinePaths(RepositoryDirectory, 'README.md')),
      'Local repository used by package-download integration test');
    StringToFile(FilenameToUriSafe(CombinePaths(RepositoryDirectory,
      'src' + PathDelim + 'component.pas')), 'unit PackageComponent;');
    StringToFile(FilenameToUriSafe(CombinePaths(RepositoryDirectory,
      'src' + PathDelim + 'nested' + PathDelim + 'nestedcomponent.pp')),
      'unit NestedPackageComponent;');
    StringToFile(FilenameToUriSafe(CombinePaths(RepositoryDirectory,
      'assets' + PathDelim + 'image.png')), 'test image data');
    StringToFile(FilenameToUriSafe(CombinePaths(RepositoryDirectory,
      'tests' + PathDelim + 'ignored.pas')), 'unit IgnoredTest;');
    StringToFile(FilenameToUriSafe(CombinePaths(RepositoryDirectory,
      'demo' + PathDelim + 'ignored.png')), 'test image data');
    StringToFile(FilenameToUriSafe(CombinePaths(RepositoryDirectory,
      'tools' + PathDelim + 'standalone' + PathDelim + 'standalone.lpi')),
      '<CONFIG/>');
    StringToFile(FilenameToUriSafe(CombinePaths(RepositoryDirectory,
      'tools' + PathDelim + 'standalone' + PathDelim + 'ignored.pas')),
      'unit StandaloneTool;');

    ExecuteCommandCheckStatus(RepositoryDirectory, 'git', ['init']);
    ExecuteCommandCheckStatus(RepositoryDirectory, 'git', ['add', '.']);
    ExecuteCommandCheckStatus(RepositoryDirectory, 'git',
      ['-c', 'user.name=Castle Engine tests', '-c',
       'user.email=cge-tests@example.invalid', 'commit', '-m',
       'Initial package test repository']);

    GitConfigCount := SysUtils.GetEnvironmentVariable(GitConfigCountName);
    GitConfigKeyName := 'GIT_CONFIG_KEY_0';
    GitConfigValueName := 'GIT_CONFIG_VALUE_0';
    GitConfigKey := SysUtils.GetEnvironmentVariable(GitConfigKeyName);
    GitConfigValue := SysUtils.GetEnvironmentVariable(GitConfigValueName);
    StagingDirectoriesBefore := FindFilesList(GetTempDir(false),
      'castle-package-*', true, []);
    try
      SetTestEnvironmentVariable(GitConfigCountName, '1');
      SetTestEnvironmentVariable(GitConfigKeyName,
        'url.' + FilenameToUriSafe(RepositoryDirectory) + '.insteadOf');
      SetTestEnvironmentVariable(GitConfigValueName, TestRepositoryUrl);

      PackageInfo.Id := 'download-integration-test';
      PackageInfo.RepoUrl := TestRepositoryUrl;
      SetLength(PackageInfo.Features, 4);
      PackageInfo.Features[0] := PackageFeatureCopyCode;
      PackageInfo.Features[1] := PackageFeatureCopyData;
      PackageInfo.Features[2] := PackageFeatureSkipTest;
      PackageInfo.Features[3] := PackageFeatureSkipTool;

      DownloadPackage(PackageInfo, ProjectDirectory);

      CodeDirectory := CombinePaths(ProjectDirectory,
        CombinePaths(PackageCodeDirectoryName, PackageInfo.Id));
      DataDirectory := CombinePaths(ProjectDirectory,
        CombinePaths(PackageDataDirectoryName, PackageInfo.Id));
      AssertTrue(FileExists(CombinePaths(CodeDirectory,
        'src' + PathDelim + 'component.pas')));
      AssertTrue(FileExists(CombinePaths(CodeDirectory,
        'src' + PathDelim + 'nested' + PathDelim + 'nestedcomponent.pp')));
      AssertTrue(FileExists(CombinePaths(DataDirectory,
        'assets' + PathDelim + 'image.png')));
      AssertFalse(FileExists(CombinePaths(CodeDirectory,
        'tests' + PathDelim + 'ignored.pas')));
      AssertFalse(FileExists(CombinePaths(DataDirectory,
        'tests' + PathDelim + 'ignored.pas')));
      AssertFalse(FileExists(CombinePaths(CodeDirectory,
        'demo' + PathDelim + 'ignored.png')));
      AssertFalse(FileExists(CombinePaths(DataDirectory,
        'demo' + PathDelim + 'ignored.png')));
      AssertFalse(DirectoryExists(CombinePaths(CodeDirectory,
        'tools' + PathDelim + 'standalone')));
      AssertFalse(DirectoryExists(CombinePaths(DataDirectory,
        'tools' + PathDelim + 'standalone')));

      StagingDirectoriesAfter := FindFilesList(GetTempDir(false),
        'castle-package-*', true, []);
      try
        AssertEquals(StagingDirectoriesBefore.Count, StagingDirectoriesAfter.Count);
      finally FreeAndNil(StagingDirectoriesAfter) end;
    finally
      SetTestEnvironmentVariable(GitConfigCountName, GitConfigCount);
      SetTestEnvironmentVariable(GitConfigKeyName, GitConfigKey);
      SetTestEnvironmentVariable(GitConfigValueName, GitConfigValue);
      FreeAndNil(StagingDirectoriesBefore);
    end;
  finally
    ClearReadOnlyAttributesRecursive(ProjectDirectory);
    RemoveNonEmptyDir(ProjectDirectory);
  end;
end;

procedure TTestToolDependencyPackages.TestSeparateToolProjectDirectory;
var
  Directory: String;
begin
  Directory := CreateTemporaryDir;
  try
    StringToFile(FilenameToUriSafe(CombinePaths(Directory, 'component.pas')),
      'unit Component;');
    AssertFalse(IsSeparateToolProjectDirectory(Directory));

    StringToFile(FilenameToUriSafe(CombinePaths(Directory, 'standalone.lpi')),
      '<CONFIG/>');
    AssertTrue(IsSeparateToolProjectDirectory(Directory));
    SysUtils.DeleteFile(CombinePaths(Directory, 'standalone.lpi'));

    StringToFile(FilenameToUriSafe(CombinePaths(Directory, 'tool.dproj')),
      '<Project/>');
    AssertTrue(IsSeparateToolProjectDirectory(Directory));
    SysUtils.DeleteFile(CombinePaths(Directory, 'tool.dproj'));

    StringToFile(FilenameToUriSafe(CombinePaths(Directory, 'app.lpr')),
      'program App;');
    AssertTrue(IsSeparateToolProjectDirectory(Directory));
  finally
    RemoveNonEmptyDir(Directory);
  end;
end;

procedure TTestToolDependencyPackages.TestPackageDataDirectory;
const
  DataExtensions: array [0..5] of String = (
    '.png', '.wav', '.glsl', '.gltf', '.castle-user-interface', '.pas'
  );
var
  Directory, FileName: String;
  I: Integer;
begin
  Directory := CreateTemporaryDir;
  try
    for I := 0 to High(DataExtensions) do
    begin
      FileName := CombinePaths(Directory, 'asset' + DataExtensions[I]);
      StringToFile(FilenameToUriSafe(FileName), 'test');
      AssertEquals(I < High(DataExtensions),
        DirectoryContainsPackageContent(Directory, false, false, false));
      AssertEquals(I = High(DataExtensions),
        DirectoryContainsPackageContent(Directory, false, false, true));
      SysUtils.DeleteFile(FileName);
    end;

    CheckForceDirectories(CombinePaths(Directory, 'tests'));
    StringToFile(FilenameToUriSafe(
      CombinePaths(Directory, 'tests' + PathDelim + 'hidden.png')), 'test');
    AssertFalse(DirectoryContainsPackageContent(Directory, true, false, false));
    AssertTrue(DirectoryContainsPackageContent(Directory, false, false, false));

    CheckForceDirectories(CombinePaths(Directory, 'tools'));
    StringToFile(FilenameToUriSafe(
      CombinePaths(Directory, 'tools' + PathDelim + 'hidden.png')), 'test');
    StringToFile(FilenameToUriSafe(
      CombinePaths(Directory, 'tools' + PathDelim + 'standalone.lpi')), '<CONFIG/>');
    AssertFalse(DirectoryContainsPackageContent(Directory, true, true, false));
    AssertTrue(DirectoryContainsPackageContent(Directory, false, false, false));
  finally
    RemoveNonEmptyDir(Directory);
  end;
end;

procedure TTestToolDependencyPackages.TestPackageCodeSearchPath;
var
  Document: TXMLDocument;
  PackageDirectory, NestedDirectory: String;
  CompilerOptions, SearchPaths: TDOMElement;
  Children: TXMLElementIterator;
  Paths: TStringList;
begin
  PackageDirectory := CreateTemporaryDir;
  Document := TXMLDocument.Create;
  try
    Document.AppendChild(Document.CreateElement('project'));
    NestedDirectory := CombinePaths(PackageDirectory, 'castle-bars');
    CheckForceDirectories(NestedDirectory);
    StringToFile(FilenameToUriSafe(CombinePaths(NestedDirectory, 'component.pas')),
      'unit Component;');
    StringToFile(FilenameToUriSafe(CombinePaths(PackageDirectory, 'root.pp')),
      'unit Root;');
    AddPackageCodeSearchPaths(Document, 'test-package', PackageDirectory);
    AddPackageCodeSearchPaths(Document, 'test-package', PackageDirectory);

    CompilerOptions := Document.DocumentElement.ChildElement('compiler_options');
    SearchPaths := CompilerOptions.ChildElement('search_paths');
    Children := SearchPaths.ChildrenIterator('path');
    Paths := TStringList.Create;
    try
      while Children.GetNext do
        Paths.Add(Children.Current.AttributeString('value'));
      AssertEquals(2, Paths.Count);
      AssertTrue(Paths.IndexOf(PackageCodeDirectoryName +
        '/test-package/castle-bars/') <> -1);
      AssertTrue(Paths.IndexOf(PackageCodeDirectoryName +
        '/test-package/') <> -1);
    finally
      FreeAndNil(Paths);
      FreeAndNil(Children);
    end;
  finally
    FreeAndNil(Document);
    RemoveNonEmptyDir(PackageDirectory);
  end;
end;

procedure TTestToolDependencyPackages.TestPackageEditorUnits;
var
  Document: TXMLDocument;
  PackageDirectory, SourceDirectory: String;
  EditorUnits: String;
begin
  PackageDirectory := CreateTemporaryDir;
  Document := TXMLDocument.Create;
  try
    Document.AppendChild(Document.CreateElement('project'));
    SourceDirectory := CombinePaths(PackageDirectory, 'source-files');
    CheckForceDirectories(SourceDirectory);
    StringToFile(FilenameToUriSafe(CombinePaths(SourceDirectory, 'component.pas')),
      'unit PackageComponent;' + LineEnding +
      'initialization' + LineEnding +
      '  RegisterSerializableComponent(TComponent, ''Component'');');
    StringToFile(FilenameToUriSafe(CombinePaths(PackageDirectory, 'other.pp')),
      'unit PackageOther;' + LineEnding +
      'initialization' + LineEnding +
      '  RegisterSerializableComponent(TOther, ''Other'');');
    AddPackageEditorUnits(Document, PackageDirectory);
    EditorUnits := Document.DocumentElement.AttributeString('editor_units');
    AssertTrue(Pos('PackageComponent', EditorUnits) <> 0);
    AssertTrue(Pos('PackageOther', EditorUnits) <> 0);

    Document.DocumentElement.SetAttribute('editor_units', 'ExistingUnit, packagecomponent');
    AddPackageEditorUnits(Document, PackageDirectory);
    AssertEquals('ExistingUnit, packagecomponent,PackageOther',
      Document.DocumentElement.AttributeString('editor_units'));
  finally
    FreeAndNil(Document);
    RemoveNonEmptyDir(PackageDirectory);
  end;
end;

procedure TTestToolDependencyPackages.TestRemovePackageFilesAndManifest;
var
  ProjectDirectory, ManifestFileName, CodeDirectory, DataDirectory: String;
  Document: TXMLDocument;
  SearchPaths: TDOMElement;
  PathElements: TXMLElementIterator;
  Paths: TStringList;
begin
  ProjectDirectory := CreateTemporaryDir;
  try
    ManifestFileName := CombinePaths(ProjectDirectory, 'CastleEngineManifest.xml');
    StringToFile(FilenameToUriSafe(ManifestFileName),
      '<?xml version="1.0" encoding="utf-8"?>' + LineEnding +
      '<project name="remove-package-test" editor_units="' +
        'ExistingUnit,PackageComponent,PackageOther">' +
      '<dependency_packages>' +
        '<package>' + FirstPackageId + '</package>' +
        '<package>' + SecondPackageId + '</package>' +
      '</dependency_packages>' +
      '<compiler_options><search_paths>' +
        '<path value="' + PackageCodeDirectoryName + '/' + FirstPackageId + '/"/>' +
        '<path value="' + PackageCodeDirectoryName + '/' + FirstPackageId + '/source-files/"/>' +
        '<path value="' + PackageCodeDirectoryName + '/' + SecondPackageId + '/"/>' +
        '<path value="other/"/>' +
      '</search_paths></compiler_options></project>' + LineEnding);

    CodeDirectory := CombinePaths(ProjectDirectory,
      CombinePaths(PackageCodeDirectoryName, FirstPackageId));
    CheckForceDirectories(CombinePaths(CodeDirectory, 'source-files'));
    StringToFile(FilenameToUriSafe(CombinePaths(
      CombinePaths(CodeDirectory, 'source-files'), 'component.pas')),
      'unit PackageComponent;' + LineEnding +
      'initialization' + LineEnding +
      '  RegisterSerializableComponent(TComponent, ''Component'');');

    DataDirectory := CombinePaths(ProjectDirectory,
      CombinePaths(PackageDataDirectoryName, FirstPackageId));
    CheckForceDirectories(DataDirectory);
    StringToFile(FilenameToUriSafe(CombinePaths(DataDirectory, 'asset.txt')),
      'package data');

    RemovePackage(ManifestFileName, FirstPackageId);

    AssertFalse(DirectoryExists(CodeDirectory));
    AssertFalse(DirectoryExists(DataDirectory));

    URLReadXML(Document, FilenameToUriSafe(ManifestFileName));
    try
      AssertEquals('ExistingUnit,PackageOther',
        Document.DocumentElement.AttributeString('editor_units'));
      SearchPaths := Document.DocumentElement.ChildElement(
        'compiler_options').ChildElement('search_paths');
      PathElements := SearchPaths.ChildrenIterator('path');
      Paths := TStringList.Create;
      try
        while PathElements.GetNext do
          Paths.Add(PathElements.Current.AttributeString('value'));
        AssertEquals(2, Paths.Count);
        AssertEquals(PackageCodeDirectoryName + '/' + SecondPackageId + '/',
          Paths[0]);
        AssertEquals('other/', Paths[1]);
      finally
        FreeAndNil(Paths);
        FreeAndNil(PathElements);
      end;
    finally
      FreeAndNil(Document);
    end;
  finally
    RemoveNonEmptyDir(ProjectDirectory);
  end;
end;

procedure TTestToolDependencyPackages.TestCommands;
var
  BuildToolExecutable, ProjectDirectory, PackageLibraryFileName,
    ManifestFileName, Output, ManifestBeforeUpdate: String;

  procedure RunBuildTool(const Parameters: array of String;
    const ExpectedExitStatus: Integer; out Output: String);
  var
    Environment: TStringList;
    ExitStatus: Integer;
  begin
    Environment := EnvironmentStrings;
    try
      Environment.Values['CASTLE_PACKAGES_LIBRARY_URL'] :=
        FilenameToUriSafe(PackageLibraryFileName);
      ExecuteCommandCapture(ProjectDirectory, BuildToolExecutable, Parameters,
        Output, ExitStatus, nil, nil, [], Environment);
    finally FreeAndNil(Environment) end;

    if ExitStatus <> ExpectedExitStatus then
      Fail(Format('Command "%s" exited with status %d instead of %d. Output: %s',
        [Parameters[0], ExitStatus, ExpectedExitStatus, Output]));
  end;

  procedure AssertPackages(const ExpectedFirst, ExpectedSecond: String);
  var
    PackageIds: TStringList;
  begin
    PackageIds := TStringList.Create;
    PackageIds.CaseSensitive := true;
    try
      ReadInstalledDependencyPackages(ManifestFileName, PackageIds);
      if ExpectedFirst = '' then
        AssertEquals(0, PackageIds.Count)
      else
      if ExpectedSecond = '' then
      begin
        AssertEquals(1, PackageIds.Count);
        AssertEquals(ExpectedFirst, PackageIds[0]);
      end else
      begin
        AssertEquals(2, PackageIds.Count);
        AssertEquals(ExpectedFirst, PackageIds[0]);
        AssertEquals(ExpectedSecond, PackageIds[1]);
      end;
    finally FreeAndNil(PackageIds) end;
  end;

begin
  BuildToolExecutable := SysUtils.GetEnvironmentVariable(
    'CASTLE_ENGINE_TEST_EXECUTABLE');
  if BuildToolExecutable = '' then
    BuildToolExecutable := CastleEnginePath + 'tools' + PathDelim +
      'build-tool' + PathDelim + 'castle-engine' + ExeExtension;
  if not RegularFileExists(BuildToolExecutable) then
    Fail('Cannot find build tool executable: ' + BuildToolExecutable);

  ProjectDirectory := CreateTemporaryDir;
  try
    ManifestFileName := CombinePaths(ProjectDirectory, 'CastleEngineManifest.xml');
    PackageLibraryFileName := CombinePaths(ProjectDirectory, 'packages.json');

    StringToFile(FilenameToUriSafe(ManifestFileName),
      '<?xml version="1.0" encoding="utf-8"?>' + LineEnding +
      '<project name="dependency-package-test">' +
      '<data exists="false" />' +
      '</project>' + LineEnding);
    StringToFile(FilenameToUriSafe(PackageLibraryFileName),
      '{"packages":[' +
      '{"id":"' + FirstPackageId + '","title":"Test package one",' +
        '"description":"","image":"","page":"https://example.invalid/one",' +
        '"author":"CGE tests","links":[],"features":["feature-one","feature-two"]},' +
      '{"id":"' + SecondPackageId + '","title":"Test package two",' +
        '"description":"","image":"","page":"https://example.invalid/two",' +
        '"author":"CGE tests","links":[],"features":[]}' +
      ']}');

    RunBuildTool(['get-installed-packages'], 0, Output);
    AssertTrue(Pos('Packages: ', Output) <> 0);
    AssertPackages('', '');

    RunBuildTool(['install-package', FirstPackageId], 0, Output);
    AssertTrue(Pos('Package features: feature-one, feature-two', Output) <> 0);
    AssertTrue(Pos('[DependencyPackages] Appended package node; writing manifest ',
      Output) <> 0);
    AssertTrue(Pos('[DependencyPackages] Manifest write completed: ',
      Output) <> 0);
    AssertPackages(FirstPackageId, '');
    RunBuildTool(['install-package', FirstPackageId], 0, Output);
    AssertTrue(Pos('refreshing installed package files', Output) <> 0);
    AssertPackages(FirstPackageId, '');
    RunBuildTool(['install-package', SecondPackageId], 0, Output);
    AssertPackages(FirstPackageId, SecondPackageId);

    RunBuildTool(['get-installed-packages'], 0, Output);
    AssertTrue(Pos('Packages: ' + FirstPackageId + ',' + SecondPackageId,
      Output) <> 0);

    ManifestBeforeUpdate := FileToString(FilenameToUriSafe(ManifestFileName));
    RunBuildTool(['update-package', FirstPackageId], 0, Output);
    AssertTrue(Pos('Package features: feature-one, feature-two', Output) <> 0);
    AssertTrue(Pos('there is no package metadata to update', Output) <> 0);
    AssertEquals(ManifestBeforeUpdate,
      FileToString(FilenameToUriSafe(ManifestFileName)));
    AssertPackages(FirstPackageId, SecondPackageId);

    RunBuildTool(['remove-package', FirstPackageId], 0, Output);
    AssertPackages(SecondPackageId, '');
    RunBuildTool(['remove-package', SecondPackageId], 0, Output);
    AssertPackages('', '');
    AssertTrue(Pos('<dependency_packages>', FileToString(
      FilenameToUriSafe(ManifestFileName))) = 0);

    RunBuildTool(['install-package', FirstPackageId], 0, Output);
    ManifestBeforeUpdate := FileToString(FilenameToUriSafe(ManifestFileName));
    RunBuildTool(['update-package', FirstPackageId], 0, Output);
    AssertEquals(ManifestBeforeUpdate,
      FileToString(FilenameToUriSafe(ManifestFileName)));

    RunBuildTool(['remove-package', 'not-installed'], 1, Output);
    AssertPackages(FirstPackageId, '');
  finally
    RemoveNonEmptyDir(ProjectDirectory);
  end;
end;

initialization
  RegisterTest(TTestToolDependencyPackages);
end.
