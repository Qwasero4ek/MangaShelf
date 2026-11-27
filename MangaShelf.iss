[Setup]
AppName=MangaShelf
AppVersion=0.1.0
DefaultDirName={localappdata}\Programs\MangaShelf
DefaultGroupName=MangaShelf
PrivilegesRequired=lowest
OutputDir=dist
OutputBaseFilename=MangaShelf-Setup
Compression=lzma2
SolidCompression=yes
[Files]
Source: "build\windows\x64\runner\Release\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
[Icons]
Name: "{group}\MangaShelf"; Filename: "{app}\manga_shelf.exe"
