// vm-only: the native folder is a dart:io file, and this code runs on native.
import 'dart:io';

import 'package:cellar/cellar.dart';
import 'package:drift/native.dart';

/// The drift database of a native volume: the engine names its file in the
/// folder.
NativeDatabase openNativeDatabase(VolumeDirectory volume) =>
    NativeDatabase(File('${volume.path}/app.db'));
