//! Checks an attestation that GitHub Actions made with sigstore: that a workflow
//! of a repository vouched for a file with a given SHA-256.
//!
//! GitHub names the workflow in a certificate from sigstore's authority, Fulcio,
//! for a key that lives for ten minutes. The log Rekor signs the time at which it
//! saw that key's signature, so the certificate still counts later.
const std = @import("std");
const roots = @import("sigstore_roots.zig");
const Str = []const u8;
const Allocator = std.mem.Allocator;
const Certificate = std.crypto.Certificate;
const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Who must have made an attestation.
pub const Signer = struct {
    /// `OWNER/NAME`, whose case does not matter, or null if only `id` counts.
    repository: ?Str,
    /// The repository's permanent number.
    id: Str,
    /// The branch or tag that was built, such as `refs/heads/main`.
    ref: Str,
    /// The workflow that signs, such as `acme/six/.github/workflows/publish.yml`.
    workflow: Str,
    /// The commit that was built, or null for any.
    commit: ?Str,
};

const Bundle = struct {
    verificationMaterial: struct {
        certificate: struct { rawBytes: Str },
        tlogEntries: []const struct {
            logIndex: Str,
            integratedTime: Str = "0",
            inclusionPromise: ?struct { signedEntryTimestamp: Str } = null,
            canonicalizedBody: Str,
        },
    },
    dsseEnvelope: struct {
        payload: Str,
        payloadType: Str,
        signatures: []const struct { sig: Str },
    },
};

/// The log's record of an attestation.
const Entry = struct {
    kind: Str,
    spec: struct {
        payloadHash: struct { algorithm: Str, value: Str },
        signatures: []const struct { signature: Str, verifier: Str },
    },
};

const Statement = struct {
    _type: Str,
    predicateType: Str,
    subject: []const struct { digest: struct { sha256: ?Str = null } },
};

/// Fails unless `bundle` is an attestation by `signer` for the file with the
/// SHA-256 `digest`, in hexadecimal. Says what is wrong with it in `log`.
pub fn verify(a: Allocator, log: *std.Io.Writer, bundle: Str, digest: Str, signer: Signer) !void {
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const parsed = std.json.parseFromSliceLeaky(Bundle, a, bundle, options) catch return refuse(log, "its attestation has a form that this Six does not know");
    const material = parsed.verificationMaterial;
    const envelope = parsed.dsseEnvelope;
    if (material.tlogEntries.len != 1 or envelope.signatures.len != 1) return refuse(log, "its attestation has a form that this Six does not know");
    const entry = material.tlogEntries[0];
    const promise = entry.inclusionPromise orelse return refuse(log, "its attestation has no signed time");

    // The log signs its entry with the time it was added.
    const log_key = try publicKey(try decode(a, roots.rekor));
    var log_id: [32]u8 = undefined;
    Sha256.hash(try decode(a, roots.rekor), &log_id, .{});
    const time = std.fmt.parseInt(i64, entry.integratedTime, 10) catch return refuse(log, "its attestation has no signed time");
    const index = std.fmt.parseInt(u64, entry.logIndex, 10) catch return refuse(log, "its attestation has no signed time");
    const signed_entry = try std.fmt.allocPrint(a, "{{\"body\":\"{s}\",\"integratedTime\":{d},\"logID\":\"{s}\",\"logIndex\":{d}}}", .{ entry.canonicalizedBody, time, std.fmt.bytesToHex(log_id, .lower), index });
    if (!signed(a, log_key, promise.signedEntryTimestamp, signed_entry)) return refuse(log, "the log's signature on its attestation is wrong");

    // Fulcio's certificate was valid then.
    const leaf_bytes = decode(a, material.certificate.rawBytes) catch return refuse(log, "its certificate is damaged");
    const leaf = (Certificate{ .buffer = leaf_bytes, .index = 0 }).parse() catch return refuse(log, "its certificate is damaged");
    const issuer = try (Certificate{ .buffer = try decode(a, roots.fulcio), .index = 0 }).parse();
    leaf.verify(issuer, time) catch |err| {
        try log.print("  its certificate does not count: {s}\n", .{@errorName(err)});
        return error.UntrustedResult;
    };

    // The certificate's key signed the statement, which is what the log saw.
    const payload = decode(a, envelope.payload) catch return refuse(log, "its attestation is damaged");
    const key = Ecdsa.PublicKey.fromSec1(leaf.pubKey()) catch return refuse(log, "its certificate has an unknown kind of key");
    const message = try std.fmt.allocPrint(a, "DSSEv1 {d} {s} {d} {s}", .{ envelope.payloadType.len, envelope.payloadType, payload.len, payload });
    if (!signed(a, key, envelope.signatures[0].sig, message)) return refuse(log, "the signature on its attestation is wrong");
    const body = std.json.parseFromSliceLeaky(Entry, a, decode(a, entry.canonicalizedBody) catch "", options) catch return refuse(log, "its log entry has a form that this Six does not know");
    var payload_hash: [32]u8 = undefined;
    Sha256.hash(payload, &payload_hash, .{});
    if (!std.mem.eql(u8, body.kind, "dsse") or !std.mem.eql(u8, body.spec.payloadHash.algorithm, "sha256") or
        !std.mem.eql(u8, body.spec.payloadHash.value, &std.fmt.bytesToHex(payload_hash, .lower)) or body.spec.signatures.len != 1 or
        !std.mem.eql(u8, body.spec.signatures[0].signature, envelope.signatures[0].sig) or
        !std.mem.eql(u8, pem(a, body.spec.signatures[0].verifier) catch "", leaf_bytes)) return refuse(log, "its log entry is for another attestation");

    // The statement is about this file.
    const statement = std.json.parseFromSliceLeaky(Statement, a, payload, options) catch return refuse(log, "its attestation has a form that this Six does not know");
    if (!std.mem.eql(u8, statement._type, "https://in-toto.io/Statement/v1") or !std.mem.eql(u8, statement.predicateType, "https://slsa.dev/provenance/v1")) return refuse(log, "its attestation has a form that this Six does not know");
    for (statement.subject) |subject| {
        if (std.mem.eql(u8, subject.digest.sha256 orelse "", digest)) break;
    } else return refuse(log, "its attestation is for another file");

    // GitHub's own machines ran the signer's workflow for it.
    const workflow = try claim(leaf_bytes, .build_signer);
    try expect(log, "issuer", "https://token.actions.githubusercontent.com", try claim(leaf_bytes, .issuer));
    try expect(log, "repository number", signer.id, try claim(leaf_bytes, .repository_id));
    if (signer.repository) |name| {
        const wanted = try std.fmt.allocPrint(a, "https://github.com/{s}", .{name});
        const found = try claim(leaf_bytes, .repository);
        if (!std.ascii.eqlIgnoreCase(wanted, found)) try expect(log, "repository", wanted, found);
    }
    try expect(log, "workflow", try std.fmt.allocPrint(a, "https://github.com/{s}", .{signer.workflow}), workflow[0 .. std.mem.findScalar(u8, workflow, '@') orelse workflow.len]);
    try expect(log, "branch or tag", signer.ref, try claim(leaf_bytes, .ref));
    try expect(log, "machine", "github-hosted", try claim(leaf_bytes, .runner));
    if (signer.commit) |commit| try expect(log, "commit", commit, try claim(leaf_bytes, .commit));
}

fn refuse(log: *std.Io.Writer, reason: Str) error{ UntrustedResult, WriteFailed } {
    try log.print("  {s}\n", .{reason});
    return error.UntrustedResult;
}

fn expect(log: *std.Io.Writer, what: Str, wanted: Str, found: Str) !void {
    if (std.mem.eql(u8, wanted, found)) return;
    try log.print("  its {s} is {f}, not {s}\n", .{ what, std.ascii.hexEscape(found, .lower), wanted });
    return error.UntrustedResult;
}

fn signed(a: Allocator, key: Ecdsa.PublicKey, signature: Str, message: Str) bool {
    const parsed = Ecdsa.Signature.fromDer(decode(a, signature) catch return false) catch return false;
    parsed.verify(message, key) catch return false;
    return true;
}

/// The point at the end of a DER public key for P-256.
fn publicKey(der: Str) !Ecdsa.PublicKey {
    if (der.len < 65) return error.InvalidKey;
    return Ecdsa.PublicKey.fromSec1(der[der.len - 65 ..]);
}

fn decode(a: Allocator, text: Str) ![]u8 {
    const decoder = std.base64.standard.Decoder;
    const bytes = try a.alloc(u8, try decoder.calcSizeForSlice(text));
    try decoder.decode(bytes, text);
    return bytes;
}

/// The bytes of a certificate in base64 of its PEM form.
fn pem(a: Allocator, text: Str) !Str {
    var joined: std.ArrayList(u8) = .empty;
    var lines = std.mem.tokenizeAny(u8, try decode(a, text), "\r\n");
    while (lines.next()) |line| if (!std.mem.startsWith(u8, line, "-----")) try joined.appendSlice(a, line);
    return decode(a, joined.items);
}

/// What Fulcio copies from GitHub's identity token into a certificate, by the
/// last number of the extension: https://github.com/sigstore/fulcio/blob/main/docs/oid-info.md
const Claim = enum(u8) {
    issuer = 8,
    build_signer = 9,
    runner = 11,
    repository = 12,
    commit = 13,
    ref = 14,
    repository_id = 15,
};

/// The text of an extension of a certificate whose signature was checked.
fn claim(certificate: Str, wanted: Claim) !Str {
    const Element = Certificate.der.Element;
    const outer = try Element.parse(certificate, 0);
    const signed_part = try Element.parse(certificate, outer.slice.start);
    var at = signed_part.slice.start;
    const extensions = while (at < signed_part.slice.end) {
        const element = try Element.parse(certificate, at);
        at = element.slice.end;
        if (@as(u8, @bitCast(element.identifier)) == 0xa3) break try Element.parse(certificate, element.slice.start);
    } else return error.UntrustedResult;
    at = extensions.slice.start;
    while (at < extensions.slice.end) {
        const extension = try Element.parse(certificate, at);
        at = extension.slice.end;
        const id = try Element.parse(certificate, extension.slice.start);
        // 1.3.6.1.4.1.57264.1, then the number.
        const prefix = "\x2b\x06\x01\x04\x01\x83\xbf\x30\x01";
        const name = certificate[id.slice.start..id.slice.end];
        if (name.len != prefix.len + 1 or !std.mem.startsWith(u8, name, prefix) or name[prefix.len] != @backingInt(wanted)) continue;
        const value = try Element.parse(certificate, id.slice.end);
        const text = try Element.parse(certificate, value.slice.start);
        if (value.identifier.tag != .octetstring or certificate[value.slice.start] != 0x0c or text.slice.end != value.slice.end) return error.UntrustedResult;
        return certificate[text.slice.start..text.slice.end];
    }
    return error.UntrustedResult;
}
