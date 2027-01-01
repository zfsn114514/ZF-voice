import 'package:material_ui/material_ui.dart';

import 'package:zfvoice_client/app/zfvoice_app.dart';
import 'package:zfvoice_client/core/local_network.dart';

void main() {
  configureLocalNetwork();
  runApp(const ZFVoiceApp());
}
