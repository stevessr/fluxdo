/// 下载状态
enum DownloadItemStatus { downloading, completed, failed }

/// 下载使用的网络出口。插件包沿用插件网络的域名与内网地址校验。
enum DownloadTransport { standard, plugin }

/// 下载记录数据模型
class DownloadItem {
  static const Object _unset = Object();

  final String id;
  final String url;
  final String fileName;
  final String savePath;
  final int fileSize; // 字节，0 表示未知
  final DateTime createdAt; // 本地生成，不走 TimeUtils
  final DownloadItemStatus status;
  final double progress; // 0.0 ~ 1.0
  final String? mimeType;
  final DownloadTransport transport;

  /// 失败或中断后保留的临时文件，用于 Range 断点续传。
  final String? partPath;
  final String? reservationMarker;

  /// 首次响应的 ETag 或 Last-Modified，续传时作为 If-Range 校验目标版本。
  final String? validator;
  final String? expectedSha256;
  final int? maxBytes;

  const DownloadItem({
    required this.id,
    required this.url,
    required this.fileName,
    required this.savePath,
    this.fileSize = 0,
    required this.createdAt,
    this.status = DownloadItemStatus.downloading,
    this.progress = 0,
    this.mimeType,
    this.transport = DownloadTransport.standard,
    this.partPath,
    this.reservationMarker,
    this.validator,
    this.expectedSha256,
    this.maxBytes,
  });

  DownloadItem copyWith({
    String? fileName,
    String? savePath,
    DownloadItemStatus? status,
    double? progress,
    int? fileSize,
    Object? partPath = _unset,
    Object? reservationMarker = _unset,
    Object? validator = _unset,
    Object? expectedSha256 = _unset,
    Object? maxBytes = _unset,
  }) => DownloadItem(
    id: id,
    url: url,
    fileName: fileName ?? this.fileName,
    savePath: savePath ?? this.savePath,
    fileSize: fileSize ?? this.fileSize,
    createdAt: createdAt,
    status: status ?? this.status,
    progress: progress ?? this.progress,
    mimeType: mimeType,
    transport: transport,
    partPath: identical(partPath, _unset) ? this.partPath : partPath as String?,
    reservationMarker: identical(reservationMarker, _unset)
        ? this.reservationMarker
        : reservationMarker as String?,
    validator: identical(validator, _unset) ? this.validator : validator as String?,
    expectedSha256: identical(expectedSha256, _unset)
        ? this.expectedSha256
        : expectedSha256 as String?,
    maxBytes: identical(maxBytes, _unset) ? this.maxBytes : maxBytes as int?,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'url': url,
    'fileName': fileName,
    'savePath': savePath,
    'fileSize': fileSize,
    'createdAt': createdAt.toIso8601String(),
    'status': status.name,
    'progress': progress,
    'mimeType': mimeType,
    'transport': transport.name,
    'partPath': partPath,
    'reservationMarker': reservationMarker,
    'validator': validator,
    'expectedSha256': expectedSha256,
    'maxBytes': maxBytes,
  };

  factory DownloadItem.fromJson(Map<String, dynamic> json) => DownloadItem(
    id: json['id'] as String,
    url: json['url'] as String,
    fileName: json['fileName'] as String,
    savePath: json['savePath'] as String,
    fileSize: json['fileSize'] as int? ?? 0,
    createdAt: DateTime.parse(json['createdAt'] as String),
    status: DownloadItemStatus.values.firstWhere(
      (e) => e.name == json['status'],
      orElse: () => DownloadItemStatus.failed,
    ),
    progress: (json['progress'] as num?)?.toDouble() ?? 0,
    mimeType: json['mimeType'] as String?,
    transport: DownloadTransport.values.firstWhere(
      (e) => e.name == json['transport'],
      orElse: () => DownloadTransport.standard,
    ),
    partPath: json['partPath'] as String?,
    reservationMarker: json['reservationMarker'] as String?,
    validator: json['validator'] as String?,
    expectedSha256: json['expectedSha256'] as String?,
    maxBytes: json['maxBytes'] as int?,
  );
}
