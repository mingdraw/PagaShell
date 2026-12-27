import 'package:get/get.dart';

/// 仅在注册时解析。需要保持懒加载的代码仍应先检查 Get.isPrepared。
T? findOptional<T>() => Get.isRegistered<T>() ? Get.find<T>() : null;
