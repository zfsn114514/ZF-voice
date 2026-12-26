import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';

import 'package:zfvoice_client/app/zfvoice_app.dart';

void main() {
  MediaKit.ensureInitialized();
  runApp(const ZFVoiceApp());
}
