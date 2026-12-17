import Net.Socket
/-! # Proto.Mqtt — MQTT broker 子集（leanux v1.4，MQTT 3.1.1）
    CONNECT/CONNACK、PUBLISH（QoS0/1，PUBACK）、SUBSCRIBE/SUBACK、
    UNSUBSCRIBE、PINGREQ/PINGRESP、DISCONNECT；topic 萬用 +/#；
    retained 訊息子集。TCP，每 client 一個 task，共享 IO.Ref 狀態。 -/
namespace Proto.Mqtt

/-- Remaining Length varint 編碼。 -/
partial def encodeVarint (n : Nat) : ByteArray :=
  if n < 128 then ⟨#[n.toUInt8]⟩
  else ⟨#[(n % 128 + 128).toUInt8]⟩ ++ encodeVarint (n / 128)

/-- varint 解碼：回 (value, bytes used)。 -/
partial def decodeVarint (b : ByteArray) (i : Nat) : Option (Nat × Nat) :=
  go i 1 0 0
where
  go (i mult acc used : Nat) : Option (Nat × Nat) :=
    if i >= b.size || used >= 4 then none
    else
      let byte := (b.get! i).toNat
      let acc := acc + (byte % 128) * mult
      if byte < 128 then some (acc, used + 1)
      else go (i + 1) (mult * 128) acc (used + 1)

def put16 (n : Nat) : ByteArray := ⟨#[(n / 256).toUInt8, n.toUInt8]⟩
def u16be (b : ByteArray) (i : Nat) : Nat := (b.get! i).toNat * 256 + (b.get! (i+1)).toNat
def putStr (s : String) : ByteArray := put16 s.length ++ s.toUTF8
def getStr (b : ByteArray) (i : Nat) : Option (String × Nat) :=
  if i + 2 > b.size then none
  else
    let len := u16be b i
    if i + 2 + len > b.size then none
    else some (String.fromUTF8! (b.extract (i + 2) (i + 2 + len)), i + 2 + len)

/-- 控制封包（子集）。 -/
inductive Packet where
  | connect (clientId : String) (keepAlive : Nat) (clean : Bool)
  | connack (rc : Nat)
  | publish (topic : String) (payload : ByteArray) (qos : Nat) (packetId : Nat)
      (retain : Bool)
  | puback (packetId : Nat)
  | subscribe (packetId : Nat) (topics : List (String × Nat))
  | suback (packetId : Nat) (granted : List Nat)
  | unsubscribe (packetId : Nat) (topics : List String)
  | pingreq | pingresp | disconnect

/-- SUBSCRIBE topics 解析助手。 -/
partial def parseSubTopics (body : ByteArray) (i : Nat)
    (acc : List (String × Nat)) : Option (List (String × Nat)) :=
  if i >= body.size then some acc.reverse
  else match getStr body i with
    | some (t, j) =>
      if j >= body.size then none
      else parseSubTopics body (j + 1) ((t, (body.get! j).toNat % 4) :: acc)
    | none => none

partial def parseUnsubTopics (body : ByteArray) (i : Nat)
    (acc : List String) : Option (List String) :=
  if i >= body.size then some acc.reverse
  else match getStr body i with
    | some (t, j) => parseUnsubTopics body j (t :: acc)
    | none => none

/-- 從緩衝解析一個封包：none = 資料不足或格式錯誤。 -/
def parsePacket (b : ByteArray) : Option (Packet × Nat) :=
  if b.size < 2 then none
  else match decodeVarint b 1 with
    | none => none
    | some (remLen, used) =>
      let total := 1 + used + remLen
      if b.size < total then none
      else
        let body := b.extract (1 + used) total
        let hdr := (b.get! 0).toNat
        let flags := hdr % 16
        let pkt : Option Packet := match hdr / 16 with
          | 1 => match getStr body 0 with
            | some (_, j) =>
              if j + 4 > body.size then none
              else match getStr body (j + 4) with
                | some (cid, _) => some (Packet.connect cid (u16be body (j + 2))
                    ((body.get! (j + 1)).toNat / 2 % 2 == 1))
                | none => none
            | none => none
          | 2 => if body.size >= 2 then some (Packet.connack (body.get! 1).toNat) else none
          | 3 => match getStr body 0 with
            | some (topic, j) =>
              let qos := flags / 2 % 4
              if qos > 0 then
                if j + 2 > body.size then none
                else some (Packet.publish topic (body.extract (j + 2) body.size)
                  qos (u16be body j) (flags % 2 == 1))
              else some (Packet.publish topic (body.extract j body.size)
                0 0 (flags % 2 == 1))
            | none => none
          | 4 => if body.size >= 2 then some (Packet.puback (u16be body 0)) else none
          | 8 => if body.size < 2 then none
            else (parseSubTopics body 2 []).map (Packet.subscribe (u16be body 0))
          | 9 => if body.size >= 2 then
              some (Packet.suback (u16be body 0)
                ((List.range (body.size - 2)).map fun i => (body.get! (2 + i)).toNat))
            else none
          | 10 => if body.size < 2 then none
            else (parseUnsubTopics body 2 []).map (Packet.unsubscribe (u16be body 0))
          | 12 => some Packet.pingreq
          | 13 => some Packet.pingresp
          | 14 => some Packet.disconnect
          | _ => none
        pkt.map fun p => (p, total)

def encodePacket : Packet → ByteArray
  | .connect cid ka clean =>
    let body := putStr "MQTT" ++ ⟨#[4, if clean then 2 else 0]⟩ ++ put16 ka ++ putStr cid
    ⟨#[0x10]⟩ ++ encodeVarint body.size ++ body
  | .connack rc => ⟨#[0x20, 2, 0, rc.toUInt8]⟩
  | .publish topic payload qos pid retain =>
    let hdr := 0x30 + qos * 2 + (if retain then 1 else 0)
    let body := putStr topic ++ (if qos > 0 then put16 pid else ByteArray.empty) ++ payload
    ⟨#[hdr.toUInt8]⟩ ++ encodeVarint body.size ++ body
  | .puback pid => ⟨#[0x40, 2]⟩ ++ put16 pid
  | .subscribe pid topics =>
    let body := put16 pid ++ topics.foldl
      (fun acc (t, q) => acc ++ putStr t ++ ⟨#[q.toUInt8]⟩) ByteArray.empty
    ⟨#[0x82]⟩ ++ encodeVarint body.size ++ body
  | .suback pid granted =>
    let body := put16 pid ++ ⟨granted.map Nat.toUInt8 |>.toArray⟩
    ⟨#[0x90]⟩ ++ encodeVarint body.size ++ body
  | .unsubscribe pid topics =>
    let body := put16 pid ++ topics.foldl
      (fun acc t => acc ++ putStr t) ByteArray.empty
    ⟨#[0xA2]⟩ ++ encodeVarint body.size ++ body
  | .pingreq => ⟨#[0xC0, 0]⟩
  | .pingresp => ⟨#[0xD0, 0]⟩
  | .disconnect => ⟨#[0xE0, 0]⟩

/-- Topic 萬用比對：+ 單層、# 多層（須在結尾）。 -/
def topicMatch (filter topic : String) : Bool :=
  go (filter.splitOn "/") (topic.splitOn "/")
where
  go : List String → List String → Bool
    | ["#"], _ => true
    | [], [] => true
    | "+" :: fs, _ :: ts => go fs ts
    | f :: fs, t :: ts => f == t && go fs ts
    | _, _ => false

/-- Broker 狀態：訂閱 (clientKey, filter, stream)、retained (topic, payload)。 -/
structure Broker where
  subs : IO.Ref (List (Nat × String × Net.Stream))
  retained : IO.Ref (List (String × ByteArray))
  nextKey : IO.Ref Nat

def newBroker : IO Broker := do
  return ⟨← IO.mkRef [], ← IO.mkRef [], ← IO.mkRef 1⟩

/-- 轉發 publish 給符合訂閱者（QoS0 轉發；excludeKey 排除發布者自身訂閱不排除，
    MQTT 預設發布者若有訂閱也會收到，故不排除）。 -/
def dispatch (br : Broker) (topic : String) (payload : ByteArray)
    (retain : Bool) : IO Unit := do
  if retain then
    br.retained.modify fun rs =>
      (topic, payload) :: rs.filter (·.1 != topic)
  let subs ← br.subs.get
  for (_, filter, stream) in subs do
    if topicMatch filter topic then
      try let _ ← stream.sendAll (encodePacket (.publish topic payload 0 0 false))
      catch _ => pure ()

/-- 處理一個 client 連線（阻塞迴圈，跑在自己的 task）。 -/
partial def handleClient (br : Broker) (stream : Net.Stream) : IO Unit := do
  let key ← br.nextKey.modifyGet fun n => (n, n + 1)
  let mut buf := ByteArray.empty
  let mut alive := true
  while alive do
    match parsePacket buf with
    | some (pkt, used) =>
      buf := buf.extract used buf.size
      match pkt with
      | .connect _ _ _ =>
        let _ ← stream.sendAll (encodePacket (.connack 0))
      | .publish topic payload qos pid retain =>
        if qos == 1 then
          let _ ← stream.sendAll (encodePacket (.puback pid))
        dispatch br topic payload retain
      | .subscribe pid topics =>
        for (filter, _) in topics do
          br.subs.modify ((key, filter, stream) :: ·)
          -- retained 立即投遞
          let rs ← br.retained.get
          for (t, p) in rs do
            if topicMatch filter t then
              let _ ← stream.sendAll (encodePacket (.publish t p 0 0 true))
        let _ ← stream.sendAll (encodePacket (.suback pid (topics.map fun _ => 0)))
      | .unsubscribe _ topics =>
        br.subs.modify fun ss =>
          ss.filter fun (k, f, _) => !(k == key && topics.contains f)
      | .pingreq =>
        let _ ← stream.sendAll (encodePacket .pingresp)
      | .disconnect => alive := false
      | _ => pure ()
    | none =>
      let chunk ← stream.recv 8192
      if chunk.isEmpty then alive := false
      else buf := buf ++ chunk
  br.subs.modify fun ss => ss.filter (·.1 != key)
  try stream.close catch _ => pure ()

/-- Broker server：accept maxClients 個連線（0=無限），每連線一 task。 -/
def serve (host : String := "127.0.0.1") (port : Nat := 1883)
    (maxClients : Nat := 0) : IO Unit := do
  let br ← newBroker
  let listener ← Net.TcpListener.bind host port
  let mut n := 0
  while maxClients == 0 || n < maxClients do
    let stream ← listener.accept
    n := n + 1
    let _ ← IO.asTask (handleClient br stream)
  -- 等待既有連線處理（測試用：短暫等待後返回，task 隨 process 結束）
  IO.sleep 500
  listener.close

theorem topic_match_samples :
    topicMatch "a/+/c" "a/b/c" = true ∧ topicMatch "a/#" "a/b/c" = true ∧
    topicMatch "a/+" "a/b/c" = false ∧ topicMatch "a/b" "a/b" = true ∧
    topicMatch "#" "x/y" = true := by native_decide
theorem varint_roundtrip :
    (decodeVarint (encodeVarint 321) 0) = some (321, 2) ∧
    (decodeVarint (encodeVarint 16384) 0) = some (16384, 3) := by native_decide
theorem publish_roundtrip :
    (match parsePacket (encodePacket (.publish "t/1" "hi".toUTF8 1 42 false)) with
     | some (.publish t p q pid _, _) =>
       (t, String.fromUTF8! p, q, pid)
     | _ => ("", "", 0, 0)) = ("t/1", "hi", 1, 42) := by native_decide

end Proto.Mqtt
