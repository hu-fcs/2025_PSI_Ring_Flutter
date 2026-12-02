import 'package:grpc/grpc.dart';

import '../proto/generated/grpc.pbgrpc.dart';

/// The existing unary exchange operations, independent of their transport.
abstract interface class ExchangeRpc {
  Future<KeyExchangeResp> exchangeKeys(KeyExchangeReq request);
  Future<PsiDone> finalizePsi(ClientFinalReq request);
  Future<ServerChallenge> exchangeChallenges(ClientChallenge request);
  Future<RingSignatureResp> exchangeRingSignatures(RingSignatureReq request);
  Future<NicknameScheduleReqResp> exchangeNicknameSchedule(
    NicknameScheduleReqResp request,
  );
  Future<NicknameScheduleAckResp> exchangeNicknameScheduleAck(
    NicknameScheduleAckReq request,
  );
  Future<Empty> outOfBandAuth(OutOfBandAuthReq request);
}

class GrpcExchangeRpc extends GrpcServiceClient implements ExchangeRpc {
  GrpcExchangeRpc(ClientChannel super.channel);
}
