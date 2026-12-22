import '../../../services/download_service.dart';
import 'metaverse_plugin_network.dart';
import 'metaverse_resource_archive.dart';

/// 把插件网络的逐跳校验流适配为下载列表可用的可续传下载流。
DownloadStreamFetcher metaversePluginDownloadStreamFetcher(
  MetaversePluginNetwork network,
) => (uri, {from, ifRange, cancelToken}) async {
  final response = await network.downloadResourceStream(
    uri,
    maxBytes: MetaverseResourceArchive.maxBytes,
    from: from,
    ifRange: ifRange,
    cancelToken: cancelToken,
  );
  return DownloadStreamResponse(
    status: response.status,
    headers: response.headers,
    body: response.body,
  );
};
