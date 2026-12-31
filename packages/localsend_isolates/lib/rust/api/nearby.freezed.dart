// GENERATED CODE - DO NOT MODIFY BY HAND
// coverage:ignore-file
// ignore_for_file: type=lint
// ignore_for_file: unused_element, deprecated_member_use, deprecated_member_use_from_same_package, use_function_type_syntax_for_parameters, unnecessary_const, avoid_init_to_null, invalid_override_different_default_values_named, prefer_expression_function_bodies, annotate_overrides, invalid_annotation_target, unnecessary_question_mark

part of 'nearby.dart';

// **************************************************************************
// FreezedGenerator
// **************************************************************************

// dart format off
T _$identity<T>(T value) => value;
/// @nodoc
mixin _$NearbyEndpointSpec {





@override
bool operator ==(Object other) {
  return identical(this, other) || (other.runtimeType == runtimeType&&other is NearbyEndpointSpec);
}


@override
int get hashCode => runtimeType.hashCode;

@override
String toString() {
  return 'NearbyEndpointSpec()';
}


}

/// @nodoc
class $NearbyEndpointSpecCopyWith<$Res>  {
$NearbyEndpointSpecCopyWith(NearbyEndpointSpec _, $Res Function(NearbyEndpointSpec) __);
}


/// Adds pattern-matching-related methods to [NearbyEndpointSpec].
extension NearbyEndpointSpecPatterns on NearbyEndpointSpec {
/// A variant of `map` that fallback to returning `orElse`.
///
/// It is equivalent to doing:
/// ```dart
/// switch (sealedClass) {
///   case final Subclass value:
///     return ...;
///   case _:
///     return orElse();
/// }
/// ```

@optionalTypeArgs TResult maybeMap<TResult extends Object?>({TResult Function( NearbyEndpointSpec_Tcp value)?  tcp,TResult Function( NearbyEndpointSpec_Managed value)?  managed,required TResult orElse(),}){
final _that = this;
switch (_that) {
case NearbyEndpointSpec_Tcp() when tcp != null:
return tcp(_that);case NearbyEndpointSpec_Managed() when managed != null:
return managed(_that);case _:
  return orElse();

}
}
/// A `switch`-like method, using callbacks.
///
/// Callbacks receives the raw object, upcasted.
/// It is equivalent to doing:
/// ```dart
/// switch (sealedClass) {
///   case final Subclass value:
///     return ...;
///   case final Subclass2 value:
///     return ...;
/// }
/// ```

@optionalTypeArgs TResult map<TResult extends Object?>({required TResult Function( NearbyEndpointSpec_Tcp value)  tcp,required TResult Function( NearbyEndpointSpec_Managed value)  managed,}){
final _that = this;
switch (_that) {
case NearbyEndpointSpec_Tcp():
return tcp(_that);case NearbyEndpointSpec_Managed():
return managed(_that);}
}
/// A variant of `map` that fallback to returning `null`.
///
/// It is equivalent to doing:
/// ```dart
/// switch (sealedClass) {
///   case final Subclass value:
///     return ...;
///   case _:
///     return null;
/// }
/// ```

@optionalTypeArgs TResult? mapOrNull<TResult extends Object?>({TResult? Function( NearbyEndpointSpec_Tcp value)?  tcp,TResult? Function( NearbyEndpointSpec_Managed value)?  managed,}){
final _that = this;
switch (_that) {
case NearbyEndpointSpec_Tcp() when tcp != null:
return tcp(_that);case NearbyEndpointSpec_Managed() when managed != null:
return managed(_that);case _:
  return null;

}
}
/// A variant of `when` that fallback to an `orElse` callback.
///
/// It is equivalent to doing:
/// ```dart
/// switch (sealedClass) {
///   case Subclass(:final field):
///     return ...;
///   case _:
///     return orElse();
/// }
/// ```

@optionalTypeArgs TResult maybeWhen<TResult extends Object?>({TResult Function( String host,  int port)?  tcp,TResult Function( String streamId)?  managed,required TResult orElse(),}) {final _that = this;
switch (_that) {
case NearbyEndpointSpec_Tcp() when tcp != null:
return tcp(_that.host,_that.port);case NearbyEndpointSpec_Managed() when managed != null:
return managed(_that.streamId);case _:
  return orElse();

}
}
/// A `switch`-like method, using callbacks.
///
/// As opposed to `map`, this offers destructuring.
/// It is equivalent to doing:
/// ```dart
/// switch (sealedClass) {
///   case Subclass(:final field):
///     return ...;
///   case Subclass2(:final field2):
///     return ...;
/// }
/// ```

@optionalTypeArgs TResult when<TResult extends Object?>({required TResult Function( String host,  int port)  tcp,required TResult Function( String streamId)  managed,}) {final _that = this;
switch (_that) {
case NearbyEndpointSpec_Tcp():
return tcp(_that.host,_that.port);case NearbyEndpointSpec_Managed():
return managed(_that.streamId);}
}
/// A variant of `when` that fallback to returning `null`
///
/// It is equivalent to doing:
/// ```dart
/// switch (sealedClass) {
///   case Subclass(:final field):
///     return ...;
///   case _:
///     return null;
/// }
/// ```

@optionalTypeArgs TResult? whenOrNull<TResult extends Object?>({TResult? Function( String host,  int port)?  tcp,TResult? Function( String streamId)?  managed,}) {final _that = this;
switch (_that) {
case NearbyEndpointSpec_Tcp() when tcp != null:
return tcp(_that.host,_that.port);case NearbyEndpointSpec_Managed() when managed != null:
return managed(_that.streamId);case _:
  return null;

}
}

}

/// @nodoc


class NearbyEndpointSpec_Tcp extends NearbyEndpointSpec {
  const NearbyEndpointSpec_Tcp({required this.host, required this.port}): super._();
  

 final  String host;
 final  int port;

/// Create a copy of NearbyEndpointSpec
/// with the given fields replaced by the non-null parameter values.
@JsonKey(includeFromJson: false, includeToJson: false)
@pragma('vm:prefer-inline')
$NearbyEndpointSpec_TcpCopyWith<NearbyEndpointSpec_Tcp> get copyWith => _$NearbyEndpointSpec_TcpCopyWithImpl<NearbyEndpointSpec_Tcp>(this, _$identity);



@override
bool operator ==(Object other) {
  return identical(this, other) || (other.runtimeType == runtimeType&&other is NearbyEndpointSpec_Tcp&&(identical(other.host, host) || other.host == host)&&(identical(other.port, port) || other.port == port));
}


@override
int get hashCode => Object.hash(runtimeType,host,port);

@override
String toString() {
  return 'NearbyEndpointSpec.tcp(host: $host, port: $port)';
}


}

/// @nodoc
abstract mixin class $NearbyEndpointSpec_TcpCopyWith<$Res> implements $NearbyEndpointSpecCopyWith<$Res> {
  factory $NearbyEndpointSpec_TcpCopyWith(NearbyEndpointSpec_Tcp value, $Res Function(NearbyEndpointSpec_Tcp) _then) = _$NearbyEndpointSpec_TcpCopyWithImpl;
@useResult
$Res call({
 String host, int port
});




}
/// @nodoc
class _$NearbyEndpointSpec_TcpCopyWithImpl<$Res>
    implements $NearbyEndpointSpec_TcpCopyWith<$Res> {
  _$NearbyEndpointSpec_TcpCopyWithImpl(this._self, this._then);

  final NearbyEndpointSpec_Tcp _self;
  final $Res Function(NearbyEndpointSpec_Tcp) _then;

/// Create a copy of NearbyEndpointSpec
/// with the given fields replaced by the non-null parameter values.
@pragma('vm:prefer-inline') $Res call({Object? host = null,Object? port = null,}) {
  return _then(NearbyEndpointSpec_Tcp(
host: null == host ? _self.host : host // ignore: cast_nullable_to_non_nullable
as String,port: null == port ? _self.port : port // ignore: cast_nullable_to_non_nullable
as int,
  ));
}


}

/// @nodoc


class NearbyEndpointSpec_Managed extends NearbyEndpointSpec {
  const NearbyEndpointSpec_Managed({required this.streamId}): super._();
  

 final  String streamId;

/// Create a copy of NearbyEndpointSpec
/// with the given fields replaced by the non-null parameter values.
@JsonKey(includeFromJson: false, includeToJson: false)
@pragma('vm:prefer-inline')
$NearbyEndpointSpec_ManagedCopyWith<NearbyEndpointSpec_Managed> get copyWith => _$NearbyEndpointSpec_ManagedCopyWithImpl<NearbyEndpointSpec_Managed>(this, _$identity);



@override
bool operator ==(Object other) {
  return identical(this, other) || (other.runtimeType == runtimeType&&other is NearbyEndpointSpec_Managed&&(identical(other.streamId, streamId) || other.streamId == streamId));
}


@override
int get hashCode => Object.hash(runtimeType,streamId);

@override
String toString() {
  return 'NearbyEndpointSpec.managed(streamId: $streamId)';
}


}

/// @nodoc
abstract mixin class $NearbyEndpointSpec_ManagedCopyWith<$Res> implements $NearbyEndpointSpecCopyWith<$Res> {
  factory $NearbyEndpointSpec_ManagedCopyWith(NearbyEndpointSpec_Managed value, $Res Function(NearbyEndpointSpec_Managed) _then) = _$NearbyEndpointSpec_ManagedCopyWithImpl;
@useResult
$Res call({
 String streamId
});




}
/// @nodoc
class _$NearbyEndpointSpec_ManagedCopyWithImpl<$Res>
    implements $NearbyEndpointSpec_ManagedCopyWith<$Res> {
  _$NearbyEndpointSpec_ManagedCopyWithImpl(this._self, this._then);

  final NearbyEndpointSpec_Managed _self;
  final $Res Function(NearbyEndpointSpec_Managed) _then;

/// Create a copy of NearbyEndpointSpec
/// with the given fields replaced by the non-null parameter values.
@pragma('vm:prefer-inline') $Res call({Object? streamId = null,}) {
  return _then(NearbyEndpointSpec_Managed(
streamId: null == streamId ? _self.streamId : streamId // ignore: cast_nullable_to_non_nullable
as String,
  ));
}


}

/// @nodoc
mixin _$NearbyEngineEvent {





@override
bool operator ==(Object other) {
  return identical(this, other) || (other.runtimeType == runtimeType&&other is NearbyEngineEvent);
}


@override
int get hashCode => runtimeType.hashCode;

@override
String toString() {
  return 'NearbyEngineEvent()';
}


}

/// @nodoc
class $NearbyEngineEventCopyWith<$Res>  {
$NearbyEngineEventCopyWith(NearbyEngineEvent _, $Res Function(NearbyEngineEvent) __);
}


/// Adds pattern-matching-related methods to [NearbyEngineEvent].
extension NearbyEngineEventPatterns on NearbyEngineEvent {
/// A variant of `map` that fallback to returning `orElse`.
///
/// It is equivalent to doing:
/// ```dart
/// switch (sealedClass) {
///   case final Subclass value:
///     return ...;
///   case _:
///     return orElse();
/// }
/// ```

@optionalTypeArgs TResult maybeMap<TResult extends Object?>({TResult Function( NearbyEngineEvent_Bound value)?  bound,TResult Function( NearbyEngineEvent_ControlOutbound value)?  controlOutbound,TResult Function( NearbyEngineEvent_ControlOutboundWritten value)?  controlOutboundWritten,TResult Function( NearbyEngineEvent_ControlHandshake value)?  controlHandshake,TResult Function( NearbyEngineEvent_ControlMessage value)?  controlMessage,TResult Function( NearbyEngineEvent_ControlClosed value)?  controlClosed,TResult Function( NearbyEngineEvent_DirectUploadProgress value)?  directUploadProgress,TResult Function( NearbyEngineEvent_DirectUploadFinished value)?  directUploadFinished,TResult Function( NearbyEngineEvent_DirectUploadFailed value)?  directUploadFailed,required TResult orElse(),}){
final _that = this;
switch (_that) {
case NearbyEngineEvent_Bound() when bound != null:
return bound(_that);case NearbyEngineEvent_ControlOutbound() when controlOutbound != null:
return controlOutbound(_that);case NearbyEngineEvent_ControlOutboundWritten() when controlOutboundWritten != null:
return controlOutboundWritten(_that);case NearbyEngineEvent_ControlHandshake() when controlHandshake != null:
return controlHandshake(_that);case NearbyEngineEvent_ControlMessage() when controlMessage != null:
return controlMessage(_that);case NearbyEngineEvent_ControlClosed() when controlClosed != null:
return controlClosed(_that);case NearbyEngineEvent_DirectUploadProgress() when directUploadProgress != null:
return directUploadProgress(_that);case NearbyEngineEvent_DirectUploadFinished() when directUploadFinished != null:
return directUploadFinished(_that);case NearbyEngineEvent_DirectUploadFailed() when directUploadFailed != null:
return directUploadFailed(_that);case _:
  return orElse();

}
}
/// A `switch`-like method, using callbacks.
///
/// Callbacks receives the raw object, upcasted.
/// It is equivalent to doing:
/// ```dart
/// switch (sealedClass) {
///   case final Subclass value:
///     return ...;
///   case final Subclass2 value:
///     return ...;
/// }
/// ```

@optionalTypeArgs TResult map<TResult extends Object?>({required TResult Function( NearbyEngineEvent_Bound value)  bound,required TResult Function( NearbyEngineEvent_ControlOutbound value)  controlOutbound,required TResult Function( NearbyEngineEvent_ControlOutboundWritten value)  controlOutboundWritten,required TResult Function( NearbyEngineEvent_ControlHandshake value)  controlHandshake,required TResult Function( NearbyEngineEvent_ControlMessage value)  controlMessage,required TResult Function( NearbyEngineEvent_ControlClosed value)  controlClosed,required TResult Function( NearbyEngineEvent_DirectUploadProgress value)  directUploadProgress,required TResult Function( NearbyEngineEvent_DirectUploadFinished value)  directUploadFinished,required TResult Function( NearbyEngineEvent_DirectUploadFailed value)  directUploadFailed,}){
final _that = this;
switch (_that) {
case NearbyEngineEvent_Bound():
return bound(_that);case NearbyEngineEvent_ControlOutbound():
return controlOutbound(_that);case NearbyEngineEvent_ControlOutboundWritten():
return controlOutboundWritten(_that);case NearbyEngineEvent_ControlHandshake():
return controlHandshake(_that);case NearbyEngineEvent_ControlMessage():
return controlMessage(_that);case NearbyEngineEvent_ControlClosed():
return controlClosed(_that);case NearbyEngineEvent_DirectUploadProgress():
return directUploadProgress(_that);case NearbyEngineEvent_DirectUploadFinished():
return directUploadFinished(_that);case NearbyEngineEvent_DirectUploadFailed():
return directUploadFailed(_that);}
}
/// A variant of `map` that fallback to returning `null`.
///
/// It is equivalent to doing:
/// ```dart
/// switch (sealedClass) {
///   case final Subclass value:
///     return ...;
///   case _:
///     return null;
/// }
/// ```

@optionalTypeArgs TResult? mapOrNull<TResult extends Object?>({TResult? Function( NearbyEngineEvent_Bound value)?  bound,TResult? Function( NearbyEngineEvent_ControlOutbound value)?  controlOutbound,TResult? Function( NearbyEngineEvent_ControlOutboundWritten value)?  controlOutboundWritten,TResult? Function( NearbyEngineEvent_ControlHandshake value)?  controlHandshake,TResult? Function( NearbyEngineEvent_ControlMessage value)?  controlMessage,TResult? Function( NearbyEngineEvent_ControlClosed value)?  controlClosed,TResult? Function( NearbyEngineEvent_DirectUploadProgress value)?  directUploadProgress,TResult? Function( NearbyEngineEvent_DirectUploadFinished value)?  directUploadFinished,TResult? Function( NearbyEngineEvent_DirectUploadFailed value)?  directUploadFailed,}){
final _that = this;
switch (_that) {
case NearbyEngineEvent_Bound() when bound != null:
return bound(_that);case NearbyEngineEvent_ControlOutbound() when controlOutbound != null:
return controlOutbound(_that);case NearbyEngineEvent_ControlOutboundWritten() when controlOutboundWritten != null:
return controlOutboundWritten(_that);case NearbyEngineEvent_ControlHandshake() when controlHandshake != null:
return controlHandshake(_that);case NearbyEngineEvent_ControlMessage() when controlMessage != null:
return controlMessage(_that);case NearbyEngineEvent_ControlClosed() when controlClosed != null:
return controlClosed(_that);case NearbyEngineEvent_DirectUploadProgress() when directUploadProgress != null:
return directUploadProgress(_that);case NearbyEngineEvent_DirectUploadFinished() when directUploadFinished != null:
return directUploadFinished(_that);case NearbyEngineEvent_DirectUploadFailed() when directUploadFailed != null:
return directUploadFailed(_that);case _:
  return null;

}
}
/// A variant of `when` that fallback to an `orElse` callback.
///
/// It is equivalent to doing:
/// ```dart
/// switch (sealedClass) {
///   case Subclass(:final field):
///     return ...;
///   case _:
///     return orElse();
/// }
/// ```

@optionalTypeArgs TResult maybeWhen<TResult extends Object?>({TResult Function( String attemptId,  int pathEpoch,  String peerFingerprint,  String? remoteAddr,  int? senderPort,  BigInt? reverseStreamId,  String leaseId)?  bound,TResult Function( String controlId,  Uint8List data,  int? seq,  bool last)?  controlOutbound,TResult Function( String controlId,  int seq)?  controlOutboundWritten,TResult Function( String controlId,  String peerFingerprint)?  controlHandshake,TResult Function( String controlId,  String envelopeJson)?  controlMessage,TResult Function( String controlId,  String reason)?  controlClosed,TResult Function( PlatformInt64 taskId,  double fraction)?  directUploadProgress,TResult Function( PlatformInt64 taskId)?  directUploadFinished,TResult Function( PlatformInt64 taskId,  String error)?  directUploadFailed,required TResult orElse(),}) {final _that = this;
switch (_that) {
case NearbyEngineEvent_Bound() when bound != null:
return bound(_that.attemptId,_that.pathEpoch,_that.peerFingerprint,_that.remoteAddr,_that.senderPort,_that.reverseStreamId,_that.leaseId);case NearbyEngineEvent_ControlOutbound() when controlOutbound != null:
return controlOutbound(_that.controlId,_that.data,_that.seq,_that.last);case NearbyEngineEvent_ControlOutboundWritten() when controlOutboundWritten != null:
return controlOutboundWritten(_that.controlId,_that.seq);case NearbyEngineEvent_ControlHandshake() when controlHandshake != null:
return controlHandshake(_that.controlId,_that.peerFingerprint);case NearbyEngineEvent_ControlMessage() when controlMessage != null:
return controlMessage(_that.controlId,_that.envelopeJson);case NearbyEngineEvent_ControlClosed() when controlClosed != null:
return controlClosed(_that.controlId,_that.reason);case NearbyEngineEvent_DirectUploadProgress() when directUploadProgress != null:
return directUploadProgress(_that.taskId,_that.fraction);case NearbyEngineEvent_DirectUploadFinished() when directUploadFinished != null:
return directUploadFinished(_that.taskId);case NearbyEngineEvent_DirectUploadFailed() when directUploadFailed != null:
return directUploadFailed(_that.taskId,_that.error);case _:
  return orElse();

}
}
/// A `switch`-like method, using callbacks.
///
/// As opposed to `map`, this offers destructuring.
/// It is equivalent to doing:
/// ```dart
/// switch (sealedClass) {
///   case Subclass(:final field):
///     return ...;
///   case Subclass2(:final field2):
///     return ...;
/// }
/// ```

@optionalTypeArgs TResult when<TResult extends Object?>({required TResult Function( String attemptId,  int pathEpoch,  String peerFingerprint,  String? remoteAddr,  int? senderPort,  BigInt? reverseStreamId,  String leaseId)  bound,required TResult Function( String controlId,  Uint8List data,  int? seq,  bool last)  controlOutbound,required TResult Function( String controlId,  int seq)  controlOutboundWritten,required TResult Function( String controlId,  String peerFingerprint)  controlHandshake,required TResult Function( String controlId,  String envelopeJson)  controlMessage,required TResult Function( String controlId,  String reason)  controlClosed,required TResult Function( PlatformInt64 taskId,  double fraction)  directUploadProgress,required TResult Function( PlatformInt64 taskId)  directUploadFinished,required TResult Function( PlatformInt64 taskId,  String error)  directUploadFailed,}) {final _that = this;
switch (_that) {
case NearbyEngineEvent_Bound():
return bound(_that.attemptId,_that.pathEpoch,_that.peerFingerprint,_that.remoteAddr,_that.senderPort,_that.reverseStreamId,_that.leaseId);case NearbyEngineEvent_ControlOutbound():
return controlOutbound(_that.controlId,_that.data,_that.seq,_that.last);case NearbyEngineEvent_ControlOutboundWritten():
return controlOutboundWritten(_that.controlId,_that.seq);case NearbyEngineEvent_ControlHandshake():
return controlHandshake(_that.controlId,_that.peerFingerprint);case NearbyEngineEvent_ControlMessage():
return controlMessage(_that.controlId,_that.envelopeJson);case NearbyEngineEvent_ControlClosed():
return controlClosed(_that.controlId,_that.reason);case NearbyEngineEvent_DirectUploadProgress():
return directUploadProgress(_that.taskId,_that.fraction);case NearbyEngineEvent_DirectUploadFinished():
return directUploadFinished(_that.taskId);case NearbyEngineEvent_DirectUploadFailed():
return directUploadFailed(_that.taskId,_that.error);}
}
/// A variant of `when` that fallback to returning `null`
///
/// It is equivalent to doing:
/// ```dart
/// switch (sealedClass) {
///   case Subclass(:final field):
///     return ...;
///   case _:
///     return null;
/// }
/// ```

@optionalTypeArgs TResult? whenOrNull<TResult extends Object?>({TResult? Function( String attemptId,  int pathEpoch,  String peerFingerprint,  String? remoteAddr,  int? senderPort,  BigInt? reverseStreamId,  String leaseId)?  bound,TResult? Function( String controlId,  Uint8List data,  int? seq,  bool last)?  controlOutbound,TResult? Function( String controlId,  int seq)?  controlOutboundWritten,TResult? Function( String controlId,  String peerFingerprint)?  controlHandshake,TResult? Function( String controlId,  String envelopeJson)?  controlMessage,TResult? Function( String controlId,  String reason)?  controlClosed,TResult? Function( PlatformInt64 taskId,  double fraction)?  directUploadProgress,TResult? Function( PlatformInt64 taskId)?  directUploadFinished,TResult? Function( PlatformInt64 taskId,  String error)?  directUploadFailed,}) {final _that = this;
switch (_that) {
case NearbyEngineEvent_Bound() when bound != null:
return bound(_that.attemptId,_that.pathEpoch,_that.peerFingerprint,_that.remoteAddr,_that.senderPort,_that.reverseStreamId,_that.leaseId);case NearbyEngineEvent_ControlOutbound() when controlOutbound != null:
return controlOutbound(_that.controlId,_that.data,_that.seq,_that.last);case NearbyEngineEvent_ControlOutboundWritten() when controlOutboundWritten != null:
return controlOutboundWritten(_that.controlId,_that.seq);case NearbyEngineEvent_ControlHandshake() when controlHandshake != null:
return controlHandshake(_that.controlId,_that.peerFingerprint);case NearbyEngineEvent_ControlMessage() when controlMessage != null:
return controlMessage(_that.controlId,_that.envelopeJson);case NearbyEngineEvent_ControlClosed() when controlClosed != null:
return controlClosed(_that.controlId,_that.reason);case NearbyEngineEvent_DirectUploadProgress() when directUploadProgress != null:
return directUploadProgress(_that.taskId,_that.fraction);case NearbyEngineEvent_DirectUploadFinished() when directUploadFinished != null:
return directUploadFinished(_that.taskId);case NearbyEngineEvent_DirectUploadFailed() when directUploadFailed != null:
return directUploadFailed(_that.taskId,_that.error);case _:
  return null;

}
}

}

/// @nodoc


class NearbyEngineEvent_Bound extends NearbyEngineEvent {
  const NearbyEngineEvent_Bound({required this.attemptId, required this.pathEpoch, required this.peerFingerprint, this.remoteAddr, this.senderPort, this.reverseStreamId, required this.leaseId}): super._();
  

 final  String attemptId;
 final  int pathEpoch;
 final  String peerFingerprint;
 final  String? remoteAddr;
 final  int? senderPort;
 final  BigInt? reverseStreamId;
 final  String leaseId;

/// Create a copy of NearbyEngineEvent
/// with the given fields replaced by the non-null parameter values.
@JsonKey(includeFromJson: false, includeToJson: false)
@pragma('vm:prefer-inline')
$NearbyEngineEvent_BoundCopyWith<NearbyEngineEvent_Bound> get copyWith => _$NearbyEngineEvent_BoundCopyWithImpl<NearbyEngineEvent_Bound>(this, _$identity);



@override
bool operator ==(Object other) {
  return identical(this, other) || (other.runtimeType == runtimeType&&other is NearbyEngineEvent_Bound&&(identical(other.attemptId, attemptId) || other.attemptId == attemptId)&&(identical(other.pathEpoch, pathEpoch) || other.pathEpoch == pathEpoch)&&(identical(other.peerFingerprint, peerFingerprint) || other.peerFingerprint == peerFingerprint)&&(identical(other.remoteAddr, remoteAddr) || other.remoteAddr == remoteAddr)&&(identical(other.senderPort, senderPort) || other.senderPort == senderPort)&&(identical(other.reverseStreamId, reverseStreamId) || other.reverseStreamId == reverseStreamId)&&(identical(other.leaseId, leaseId) || other.leaseId == leaseId));
}


@override
int get hashCode => Object.hash(runtimeType,attemptId,pathEpoch,peerFingerprint,remoteAddr,senderPort,reverseStreamId,leaseId);

@override
String toString() {
  return 'NearbyEngineEvent.bound(attemptId: $attemptId, pathEpoch: $pathEpoch, peerFingerprint: $peerFingerprint, remoteAddr: $remoteAddr, senderPort: $senderPort, reverseStreamId: $reverseStreamId, leaseId: $leaseId)';
}


}

/// @nodoc
abstract mixin class $NearbyEngineEvent_BoundCopyWith<$Res> implements $NearbyEngineEventCopyWith<$Res> {
  factory $NearbyEngineEvent_BoundCopyWith(NearbyEngineEvent_Bound value, $Res Function(NearbyEngineEvent_Bound) _then) = _$NearbyEngineEvent_BoundCopyWithImpl;
@useResult
$Res call({
 String attemptId, int pathEpoch, String peerFingerprint, String? remoteAddr, int? senderPort, BigInt? reverseStreamId, String leaseId
});




}
/// @nodoc
class _$NearbyEngineEvent_BoundCopyWithImpl<$Res>
    implements $NearbyEngineEvent_BoundCopyWith<$Res> {
  _$NearbyEngineEvent_BoundCopyWithImpl(this._self, this._then);

  final NearbyEngineEvent_Bound _self;
  final $Res Function(NearbyEngineEvent_Bound) _then;

/// Create a copy of NearbyEngineEvent
/// with the given fields replaced by the non-null parameter values.
@pragma('vm:prefer-inline') $Res call({Object? attemptId = null,Object? pathEpoch = null,Object? peerFingerprint = null,Object? remoteAddr = freezed,Object? senderPort = freezed,Object? reverseStreamId = freezed,Object? leaseId = null,}) {
  return _then(NearbyEngineEvent_Bound(
attemptId: null == attemptId ? _self.attemptId : attemptId // ignore: cast_nullable_to_non_nullable
as String,pathEpoch: null == pathEpoch ? _self.pathEpoch : pathEpoch // ignore: cast_nullable_to_non_nullable
as int,peerFingerprint: null == peerFingerprint ? _self.peerFingerprint : peerFingerprint // ignore: cast_nullable_to_non_nullable
as String,remoteAddr: freezed == remoteAddr ? _self.remoteAddr : remoteAddr // ignore: cast_nullable_to_non_nullable
as String?,senderPort: freezed == senderPort ? _self.senderPort : senderPort // ignore: cast_nullable_to_non_nullable
as int?,reverseStreamId: freezed == reverseStreamId ? _self.reverseStreamId : reverseStreamId // ignore: cast_nullable_to_non_nullable
as BigInt?,leaseId: null == leaseId ? _self.leaseId : leaseId // ignore: cast_nullable_to_non_nullable
as String,
  ));
}


}

/// @nodoc


class NearbyEngineEvent_ControlOutbound extends NearbyEngineEvent {
  const NearbyEngineEvent_ControlOutbound({required this.controlId, required this.data, this.seq, this.last = false}): super._();
  

 final  String controlId;
 final  Uint8List data;
 final  int? seq;
@JsonKey() final  bool last;

/// Create a copy of NearbyEngineEvent
/// with the given fields replaced by the non-null parameter values.
@JsonKey(includeFromJson: false, includeToJson: false)
@pragma('vm:prefer-inline')
$NearbyEngineEvent_ControlOutboundCopyWith<NearbyEngineEvent_ControlOutbound> get copyWith => _$NearbyEngineEvent_ControlOutboundCopyWithImpl<NearbyEngineEvent_ControlOutbound>(this, _$identity);



@override
bool operator ==(Object other) {
  return identical(this, other) || (other.runtimeType == runtimeType&&other is NearbyEngineEvent_ControlOutbound&&(identical(other.controlId, controlId) || other.controlId == controlId)&&const DeepCollectionEquality().equals(other.data, data)&&(identical(other.seq, seq) || other.seq == seq)&&(identical(other.last, last) || other.last == last));
}


@override
int get hashCode => Object.hash(runtimeType,controlId,const DeepCollectionEquality().hash(data),seq,last);

@override
String toString() {
  return 'NearbyEngineEvent.controlOutbound(controlId: $controlId, data: $data, seq: $seq, last: $last)';
}


}

/// @nodoc
abstract mixin class $NearbyEngineEvent_ControlOutboundCopyWith<$Res> implements $NearbyEngineEventCopyWith<$Res> {
  factory $NearbyEngineEvent_ControlOutboundCopyWith(NearbyEngineEvent_ControlOutbound value, $Res Function(NearbyEngineEvent_ControlOutbound) _then) = _$NearbyEngineEvent_ControlOutboundCopyWithImpl;
@useResult
$Res call({
 String controlId, Uint8List data, int? seq, bool last
});




}
/// @nodoc
class _$NearbyEngineEvent_ControlOutboundCopyWithImpl<$Res>
    implements $NearbyEngineEvent_ControlOutboundCopyWith<$Res> {
  _$NearbyEngineEvent_ControlOutboundCopyWithImpl(this._self, this._then);

  final NearbyEngineEvent_ControlOutbound _self;
  final $Res Function(NearbyEngineEvent_ControlOutbound) _then;

/// Create a copy of NearbyEngineEvent
/// with the given fields replaced by the non-null parameter values.
@pragma('vm:prefer-inline') $Res call({Object? controlId = null,Object? data = null,Object? seq = freezed,Object? last = null,}) {
  return _then(NearbyEngineEvent_ControlOutbound(
controlId: null == controlId ? _self.controlId : controlId // ignore: cast_nullable_to_non_nullable
as String,data: null == data ? _self.data : data // ignore: cast_nullable_to_non_nullable
as Uint8List,seq: freezed == seq ? _self.seq : seq // ignore: cast_nullable_to_non_nullable
as int?,last: null == last ? _self.last : last // ignore: cast_nullable_to_non_nullable
as bool,
  ));
}


}

/// @nodoc


class NearbyEngineEvent_ControlOutboundWritten extends NearbyEngineEvent {
  const NearbyEngineEvent_ControlOutboundWritten({required this.controlId, required this.seq}): super._();
  

 final  String controlId;
 final  int seq;

/// Create a copy of NearbyEngineEvent
/// with the given fields replaced by the non-null parameter values.
@JsonKey(includeFromJson: false, includeToJson: false)
@pragma('vm:prefer-inline')
$NearbyEngineEvent_ControlOutboundWrittenCopyWith<NearbyEngineEvent_ControlOutboundWritten> get copyWith => _$NearbyEngineEvent_ControlOutboundWrittenCopyWithImpl<NearbyEngineEvent_ControlOutboundWritten>(this, _$identity);



@override
bool operator ==(Object other) {
  return identical(this, other) || (other.runtimeType == runtimeType&&other is NearbyEngineEvent_ControlOutboundWritten&&(identical(other.controlId, controlId) || other.controlId == controlId)&&(identical(other.seq, seq) || other.seq == seq));
}


@override
int get hashCode => Object.hash(runtimeType,controlId,seq);

@override
String toString() {
  return 'NearbyEngineEvent.controlOutboundWritten(controlId: $controlId, seq: $seq)';
}


}

/// @nodoc
abstract mixin class $NearbyEngineEvent_ControlOutboundWrittenCopyWith<$Res> implements $NearbyEngineEventCopyWith<$Res> {
  factory $NearbyEngineEvent_ControlOutboundWrittenCopyWith(NearbyEngineEvent_ControlOutboundWritten value, $Res Function(NearbyEngineEvent_ControlOutboundWritten) _then) = _$NearbyEngineEvent_ControlOutboundWrittenCopyWithImpl;
@useResult
$Res call({
 String controlId, int seq
});




}
/// @nodoc
class _$NearbyEngineEvent_ControlOutboundWrittenCopyWithImpl<$Res>
    implements $NearbyEngineEvent_ControlOutboundWrittenCopyWith<$Res> {
  _$NearbyEngineEvent_ControlOutboundWrittenCopyWithImpl(this._self, this._then);

  final NearbyEngineEvent_ControlOutboundWritten _self;
  final $Res Function(NearbyEngineEvent_ControlOutboundWritten) _then;

/// Create a copy of NearbyEngineEvent
/// with the given fields replaced by the non-null parameter values.
@pragma('vm:prefer-inline') $Res call({Object? controlId = null,Object? seq = null,}) {
  return _then(NearbyEngineEvent_ControlOutboundWritten(
controlId: null == controlId ? _self.controlId : controlId // ignore: cast_nullable_to_non_nullable
as String,seq: null == seq ? _self.seq : seq // ignore: cast_nullable_to_non_nullable
as int,
  ));
}


}

/// @nodoc


class NearbyEngineEvent_ControlHandshake extends NearbyEngineEvent {
  const NearbyEngineEvent_ControlHandshake({required this.controlId, required this.peerFingerprint}): super._();
  

 final  String controlId;
 final  String peerFingerprint;

/// Create a copy of NearbyEngineEvent
/// with the given fields replaced by the non-null parameter values.
@JsonKey(includeFromJson: false, includeToJson: false)
@pragma('vm:prefer-inline')
$NearbyEngineEvent_ControlHandshakeCopyWith<NearbyEngineEvent_ControlHandshake> get copyWith => _$NearbyEngineEvent_ControlHandshakeCopyWithImpl<NearbyEngineEvent_ControlHandshake>(this, _$identity);



@override
bool operator ==(Object other) {
  return identical(this, other) || (other.runtimeType == runtimeType&&other is NearbyEngineEvent_ControlHandshake&&(identical(other.controlId, controlId) || other.controlId == controlId)&&(identical(other.peerFingerprint, peerFingerprint) || other.peerFingerprint == peerFingerprint));
}


@override
int get hashCode => Object.hash(runtimeType,controlId,peerFingerprint);

@override
String toString() {
  return 'NearbyEngineEvent.controlHandshake(controlId: $controlId, peerFingerprint: $peerFingerprint)';
}


}

/// @nodoc
abstract mixin class $NearbyEngineEvent_ControlHandshakeCopyWith<$Res> implements $NearbyEngineEventCopyWith<$Res> {
  factory $NearbyEngineEvent_ControlHandshakeCopyWith(NearbyEngineEvent_ControlHandshake value, $Res Function(NearbyEngineEvent_ControlHandshake) _then) = _$NearbyEngineEvent_ControlHandshakeCopyWithImpl;
@useResult
$Res call({
 String controlId, String peerFingerprint
});




}
/// @nodoc
class _$NearbyEngineEvent_ControlHandshakeCopyWithImpl<$Res>
    implements $NearbyEngineEvent_ControlHandshakeCopyWith<$Res> {
  _$NearbyEngineEvent_ControlHandshakeCopyWithImpl(this._self, this._then);

  final NearbyEngineEvent_ControlHandshake _self;
  final $Res Function(NearbyEngineEvent_ControlHandshake) _then;

/// Create a copy of NearbyEngineEvent
/// with the given fields replaced by the non-null parameter values.
@pragma('vm:prefer-inline') $Res call({Object? controlId = null,Object? peerFingerprint = null,}) {
  return _then(NearbyEngineEvent_ControlHandshake(
controlId: null == controlId ? _self.controlId : controlId // ignore: cast_nullable_to_non_nullable
as String,peerFingerprint: null == peerFingerprint ? _self.peerFingerprint : peerFingerprint // ignore: cast_nullable_to_non_nullable
as String,
  ));
}


}

/// @nodoc


class NearbyEngineEvent_ControlMessage extends NearbyEngineEvent {
  const NearbyEngineEvent_ControlMessage({required this.controlId, required this.envelopeJson}): super._();
  

 final  String controlId;
 final  String envelopeJson;

/// Create a copy of NearbyEngineEvent
/// with the given fields replaced by the non-null parameter values.
@JsonKey(includeFromJson: false, includeToJson: false)
@pragma('vm:prefer-inline')
$NearbyEngineEvent_ControlMessageCopyWith<NearbyEngineEvent_ControlMessage> get copyWith => _$NearbyEngineEvent_ControlMessageCopyWithImpl<NearbyEngineEvent_ControlMessage>(this, _$identity);



@override
bool operator ==(Object other) {
  return identical(this, other) || (other.runtimeType == runtimeType&&other is NearbyEngineEvent_ControlMessage&&(identical(other.controlId, controlId) || other.controlId == controlId)&&(identical(other.envelopeJson, envelopeJson) || other.envelopeJson == envelopeJson));
}


@override
int get hashCode => Object.hash(runtimeType,controlId,envelopeJson);

@override
String toString() {
  return 'NearbyEngineEvent.controlMessage(controlId: $controlId, envelopeJson: $envelopeJson)';
}


}

/// @nodoc
abstract mixin class $NearbyEngineEvent_ControlMessageCopyWith<$Res> implements $NearbyEngineEventCopyWith<$Res> {
  factory $NearbyEngineEvent_ControlMessageCopyWith(NearbyEngineEvent_ControlMessage value, $Res Function(NearbyEngineEvent_ControlMessage) _then) = _$NearbyEngineEvent_ControlMessageCopyWithImpl;
@useResult
$Res call({
 String controlId, String envelopeJson
});




}
/// @nodoc
class _$NearbyEngineEvent_ControlMessageCopyWithImpl<$Res>
    implements $NearbyEngineEvent_ControlMessageCopyWith<$Res> {
  _$NearbyEngineEvent_ControlMessageCopyWithImpl(this._self, this._then);

  final NearbyEngineEvent_ControlMessage _self;
  final $Res Function(NearbyEngineEvent_ControlMessage) _then;

/// Create a copy of NearbyEngineEvent
/// with the given fields replaced by the non-null parameter values.
@pragma('vm:prefer-inline') $Res call({Object? controlId = null,Object? envelopeJson = null,}) {
  return _then(NearbyEngineEvent_ControlMessage(
controlId: null == controlId ? _self.controlId : controlId // ignore: cast_nullable_to_non_nullable
as String,envelopeJson: null == envelopeJson ? _self.envelopeJson : envelopeJson // ignore: cast_nullable_to_non_nullable
as String,
  ));
}


}

/// @nodoc


class NearbyEngineEvent_ControlClosed extends NearbyEngineEvent {
  const NearbyEngineEvent_ControlClosed({required this.controlId, required this.reason}): super._();
  

 final  String controlId;
 final  String reason;

/// Create a copy of NearbyEngineEvent
/// with the given fields replaced by the non-null parameter values.
@JsonKey(includeFromJson: false, includeToJson: false)
@pragma('vm:prefer-inline')
$NearbyEngineEvent_ControlClosedCopyWith<NearbyEngineEvent_ControlClosed> get copyWith => _$NearbyEngineEvent_ControlClosedCopyWithImpl<NearbyEngineEvent_ControlClosed>(this, _$identity);



@override
bool operator ==(Object other) {
  return identical(this, other) || (other.runtimeType == runtimeType&&other is NearbyEngineEvent_ControlClosed&&(identical(other.controlId, controlId) || other.controlId == controlId)&&(identical(other.reason, reason) || other.reason == reason));
}


@override
int get hashCode => Object.hash(runtimeType,controlId,reason);

@override
String toString() {
  return 'NearbyEngineEvent.controlClosed(controlId: $controlId, reason: $reason)';
}


}

/// @nodoc
abstract mixin class $NearbyEngineEvent_ControlClosedCopyWith<$Res> implements $NearbyEngineEventCopyWith<$Res> {
  factory $NearbyEngineEvent_ControlClosedCopyWith(NearbyEngineEvent_ControlClosed value, $Res Function(NearbyEngineEvent_ControlClosed) _then) = _$NearbyEngineEvent_ControlClosedCopyWithImpl;
@useResult
$Res call({
 String controlId, String reason
});




}
/// @nodoc
class _$NearbyEngineEvent_ControlClosedCopyWithImpl<$Res>
    implements $NearbyEngineEvent_ControlClosedCopyWith<$Res> {
  _$NearbyEngineEvent_ControlClosedCopyWithImpl(this._self, this._then);

  final NearbyEngineEvent_ControlClosed _self;
  final $Res Function(NearbyEngineEvent_ControlClosed) _then;

/// Create a copy of NearbyEngineEvent
/// with the given fields replaced by the non-null parameter values.
@pragma('vm:prefer-inline') $Res call({Object? controlId = null,Object? reason = null,}) {
  return _then(NearbyEngineEvent_ControlClosed(
controlId: null == controlId ? _self.controlId : controlId // ignore: cast_nullable_to_non_nullable
as String,reason: null == reason ? _self.reason : reason // ignore: cast_nullable_to_non_nullable
as String,
  ));
}


}

/// @nodoc


class NearbyEngineEvent_DirectUploadProgress extends NearbyEngineEvent {
  const NearbyEngineEvent_DirectUploadProgress({required this.taskId, required this.fraction}): super._();
  

 final  PlatformInt64 taskId;
 final  double fraction;

/// Create a copy of NearbyEngineEvent
/// with the given fields replaced by the non-null parameter values.
@JsonKey(includeFromJson: false, includeToJson: false)
@pragma('vm:prefer-inline')
$NearbyEngineEvent_DirectUploadProgressCopyWith<NearbyEngineEvent_DirectUploadProgress> get copyWith => _$NearbyEngineEvent_DirectUploadProgressCopyWithImpl<NearbyEngineEvent_DirectUploadProgress>(this, _$identity);



@override
bool operator ==(Object other) {
  return identical(this, other) || (other.runtimeType == runtimeType&&other is NearbyEngineEvent_DirectUploadProgress&&(identical(other.taskId, taskId) || other.taskId == taskId)&&(identical(other.fraction, fraction) || other.fraction == fraction));
}


@override
int get hashCode => Object.hash(runtimeType,taskId,fraction);

@override
String toString() {
  return 'NearbyEngineEvent.directUploadProgress(taskId: $taskId, fraction: $fraction)';
}


}

/// @nodoc
abstract mixin class $NearbyEngineEvent_DirectUploadProgressCopyWith<$Res> implements $NearbyEngineEventCopyWith<$Res> {
  factory $NearbyEngineEvent_DirectUploadProgressCopyWith(NearbyEngineEvent_DirectUploadProgress value, $Res Function(NearbyEngineEvent_DirectUploadProgress) _then) = _$NearbyEngineEvent_DirectUploadProgressCopyWithImpl;
@useResult
$Res call({
 PlatformInt64 taskId, double fraction
});




}
/// @nodoc
class _$NearbyEngineEvent_DirectUploadProgressCopyWithImpl<$Res>
    implements $NearbyEngineEvent_DirectUploadProgressCopyWith<$Res> {
  _$NearbyEngineEvent_DirectUploadProgressCopyWithImpl(this._self, this._then);

  final NearbyEngineEvent_DirectUploadProgress _self;
  final $Res Function(NearbyEngineEvent_DirectUploadProgress) _then;

/// Create a copy of NearbyEngineEvent
/// with the given fields replaced by the non-null parameter values.
@pragma('vm:prefer-inline') $Res call({Object? taskId = null,Object? fraction = null,}) {
  return _then(NearbyEngineEvent_DirectUploadProgress(
taskId: null == taskId ? _self.taskId : taskId // ignore: cast_nullable_to_non_nullable
as PlatformInt64,fraction: null == fraction ? _self.fraction : fraction // ignore: cast_nullable_to_non_nullable
as double,
  ));
}


}

/// @nodoc


class NearbyEngineEvent_DirectUploadFinished extends NearbyEngineEvent {
  const NearbyEngineEvent_DirectUploadFinished({required this.taskId}): super._();
  

 final  PlatformInt64 taskId;

/// Create a copy of NearbyEngineEvent
/// with the given fields replaced by the non-null parameter values.
@JsonKey(includeFromJson: false, includeToJson: false)
@pragma('vm:prefer-inline')
$NearbyEngineEvent_DirectUploadFinishedCopyWith<NearbyEngineEvent_DirectUploadFinished> get copyWith => _$NearbyEngineEvent_DirectUploadFinishedCopyWithImpl<NearbyEngineEvent_DirectUploadFinished>(this, _$identity);



@override
bool operator ==(Object other) {
  return identical(this, other) || (other.runtimeType == runtimeType&&other is NearbyEngineEvent_DirectUploadFinished&&(identical(other.taskId, taskId) || other.taskId == taskId));
}


@override
int get hashCode => Object.hash(runtimeType,taskId);

@override
String toString() {
  return 'NearbyEngineEvent.directUploadFinished(taskId: $taskId)';
}


}

/// @nodoc
abstract mixin class $NearbyEngineEvent_DirectUploadFinishedCopyWith<$Res> implements $NearbyEngineEventCopyWith<$Res> {
  factory $NearbyEngineEvent_DirectUploadFinishedCopyWith(NearbyEngineEvent_DirectUploadFinished value, $Res Function(NearbyEngineEvent_DirectUploadFinished) _then) = _$NearbyEngineEvent_DirectUploadFinishedCopyWithImpl;
@useResult
$Res call({
 PlatformInt64 taskId
});




}
/// @nodoc
class _$NearbyEngineEvent_DirectUploadFinishedCopyWithImpl<$Res>
    implements $NearbyEngineEvent_DirectUploadFinishedCopyWith<$Res> {
  _$NearbyEngineEvent_DirectUploadFinishedCopyWithImpl(this._self, this._then);

  final NearbyEngineEvent_DirectUploadFinished _self;
  final $Res Function(NearbyEngineEvent_DirectUploadFinished) _then;

/// Create a copy of NearbyEngineEvent
/// with the given fields replaced by the non-null parameter values.
@pragma('vm:prefer-inline') $Res call({Object? taskId = null,}) {
  return _then(NearbyEngineEvent_DirectUploadFinished(
taskId: null == taskId ? _self.taskId : taskId // ignore: cast_nullable_to_non_nullable
as PlatformInt64,
  ));
}


}

/// @nodoc


class NearbyEngineEvent_DirectUploadFailed extends NearbyEngineEvent {
  const NearbyEngineEvent_DirectUploadFailed({required this.taskId, required this.error}): super._();
  

 final  PlatformInt64 taskId;
 final  String error;

/// Create a copy of NearbyEngineEvent
/// with the given fields replaced by the non-null parameter values.
@JsonKey(includeFromJson: false, includeToJson: false)
@pragma('vm:prefer-inline')
$NearbyEngineEvent_DirectUploadFailedCopyWith<NearbyEngineEvent_DirectUploadFailed> get copyWith => _$NearbyEngineEvent_DirectUploadFailedCopyWithImpl<NearbyEngineEvent_DirectUploadFailed>(this, _$identity);



@override
bool operator ==(Object other) {
  return identical(this, other) || (other.runtimeType == runtimeType&&other is NearbyEngineEvent_DirectUploadFailed&&(identical(other.taskId, taskId) || other.taskId == taskId)&&(identical(other.error, error) || other.error == error));
}


@override
int get hashCode => Object.hash(runtimeType,taskId,error);

@override
String toString() {
  return 'NearbyEngineEvent.directUploadFailed(taskId: $taskId, error: $error)';
}


}

/// @nodoc
abstract mixin class $NearbyEngineEvent_DirectUploadFailedCopyWith<$Res> implements $NearbyEngineEventCopyWith<$Res> {
  factory $NearbyEngineEvent_DirectUploadFailedCopyWith(NearbyEngineEvent_DirectUploadFailed value, $Res Function(NearbyEngineEvent_DirectUploadFailed) _then) = _$NearbyEngineEvent_DirectUploadFailedCopyWithImpl;
@useResult
$Res call({
 PlatformInt64 taskId, String error
});




}
/// @nodoc
class _$NearbyEngineEvent_DirectUploadFailedCopyWithImpl<$Res>
    implements $NearbyEngineEvent_DirectUploadFailedCopyWith<$Res> {
  _$NearbyEngineEvent_DirectUploadFailedCopyWithImpl(this._self, this._then);

  final NearbyEngineEvent_DirectUploadFailed _self;
  final $Res Function(NearbyEngineEvent_DirectUploadFailed) _then;

/// Create a copy of NearbyEngineEvent
/// with the given fields replaced by the non-null parameter values.
@pragma('vm:prefer-inline') $Res call({Object? taskId = null,Object? error = null,}) {
  return _then(NearbyEngineEvent_DirectUploadFailed(
taskId: null == taskId ? _self.taskId : taskId // ignore: cast_nullable_to_non_nullable
as PlatformInt64,error: null == error ? _self.error : error // ignore: cast_nullable_to_non_nullable
as String,
  ));
}


}

// dart format on
