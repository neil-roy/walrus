// Copyright (c) Walrus Foundation
// SPDX-License-Identifier: Apache-2.0

use alloc::vec::Vec;
use core::marker::PhantomData;

use fastcrypto::{
    bls12381::min_pk::BLS12381AggregateSignature,
    error::FastCryptoError,
    traits::AggregateAuthenticator,
};
use serde::{Deserialize, Serialize, de::DeserializeOwned};

use super::{Confirmation, InvalidBlobIdMsg, SignedMessage};
use crate::PublicKey;

/// A certificate from storage nodes over a [`super::storage_confirmation::Confirmation`].
pub type ConfirmationCertificate = ProtocolMessageCertificate<Confirmation>;

/// A certificate from storage nodes over a [`super::invalid_blob_id::InvalidBlobIdMsg`].
pub type InvalidBlobCertificate = ProtocolMessageCertificate<InvalidBlobIdMsg>;

/// A certificate from storage nodes over a protocol message.
#[derive(Debug, Serialize, Deserialize, PartialEq, Eq, Clone)]
pub struct ProtocolMessageCertificate<T> {
    /// The indices of the signing nodes.
    pub signers: Vec<u16>,
    /// The BCS-encoded message.
    pub serialized_message: Vec<u8>,
    /// The aggregate signature over the BCS encoded confirmation.
    pub signature: BLS12381AggregateSignature,
    #[serde(skip)]
    message_type: PhantomData<T>,
}

impl<T> ProtocolMessageCertificate<T> {
    /// Constructs a new certificate from a list of signer indices, a serialized message
    /// and an aggregate signature over that message.
    pub fn new(
        signers: Vec<u16>,
        serialized_message: Vec<u8>,
        signature: BLS12381AggregateSignature,
    ) -> Self {
        Self {
            signers,
            serialized_message,
            signature,
            message_type: PhantomData,
        }
    }

    /// Constructs a new certificate from a collection of signed messages and a list of signer
    /// indices.
    pub fn from_signed_messages_and_indices<I>(
        signed_messages: I,
        signer_indices: Vec<u16>,
    ) -> Result<Self, CertificateError>
    where
        I: IntoIterator<Item = SignedMessage<T>>,
    {
        let mut signed_messages = signed_messages.into_iter();
        let Some(first) = signed_messages.next() else {
            return Err(CertificateError::MessageMismatch);
        };
        let signatures: Vec<_> = core::iter::once(Ok(first.signature))
            .chain(signed_messages.map(|message| {
                (first.serialized_message == message.serialized_message)
                    .then_some(message.signature)
                    .ok_or(CertificateError::MessageMismatch)
            }))
            .collect::<Result<_, _>>()?;

        Ok(Self {
            signers: signer_indices,
            serialized_message: first.serialized_message,
            signature: BLS12381AggregateSignature::aggregate(&signatures)?,
            message_type: PhantomData,
        })
    }
}

impl<T: DeserializeOwned> ProtocolMessageCertificate<T> {
    /// Verifies the aggregate signature of the certificate and returns the deserialized message.
    ///
    /// `signer_public_keys` must hold the public keys of the nodes listed in [`Self::signers`],
    /// in the same order. Mapping signer indices to public keys requires the committee of the
    /// message's epoch, and it is therefore the responsibility of the caller, as is checking that
    /// the signers carry enough weight. The message's epoch and contents are *not* checked here.
    ///
    /// Aggregate verification over a single message is safe against rogue-key attacks because
    /// Walrus storage nodes register their keys with a proof of possession.
    pub fn verify_signature_and_get_message(
        &self,
        signer_public_keys: &[PublicKey],
    ) -> Result<T, CertificateVerificationError> {
        if signer_public_keys.len() != self.signers.len() {
            return Err(CertificateVerificationError::SignerCountMismatch {
                signers: self.signers.len(),
                public_keys: signer_public_keys.len(),
            });
        }
        self.signature
            .verify(signer_public_keys, &self.serialized_message)?;
        bcs::from_bytes(&self.serialized_message)
            .map_err(|_| CertificateVerificationError::InvalidMessage)
    }
}

/// Error returned when a certificate fails verification.
#[derive(Debug, thiserror::Error)]
pub enum CertificateVerificationError {
    /// The number of provided public keys does not match the number of signers.
    #[error("certificate has {signers} signers but {public_keys} public keys were provided")]
    SignerCountMismatch {
        /// The number of signers listed in the certificate.
        signers: usize,
        /// The number of public keys provided.
        public_keys: usize,
    },
    /// The aggregate signature is invalid.
    #[error("invalid aggregate signature: {0}")]
    InvalidSignature(#[from] FastCryptoError),
    /// The certified message could not be deserialized.
    #[error("the certified message could not be deserialized")]
    InvalidMessage,
}

/// Error returned a certificate cannot be created from the provided signed messages.
#[derive(Debug, thiserror::Error)]
pub enum CertificateError {
    /// The signature aggregation failed.
    #[error(transparent)]
    SignatureAggregation(#[from] FastCryptoError),
    /// The message content is not as expected.
    #[error("the signed messages differ")]
    MessageMismatch,
}

#[cfg(test)]
mod tests {
    use rand::{SeedableRng as _, rngs::StdRng};

    use super::*;
    use crate::{BlobId, keys::ProtocolKeyPair, messages::BlobPersistenceType};

    fn key_pairs(n: u64) -> Vec<ProtocolKeyPair> {
        (0..n)
            .map(|seed| ProtocolKeyPair::generate_with_rng(&mut StdRng::seed_from_u64(seed)))
            .collect()
    }

    fn certificate(key_pairs: &[ProtocolKeyPair], blob_id: BlobId) -> ConfirmationCertificate {
        let confirmation = Confirmation::new(3, blob_id, BlobPersistenceType::Permanent);
        let signed = key_pairs
            .iter()
            .map(|key_pair| key_pair.sign_message(&confirmation));
        let signers = (0..key_pairs.len())
            .map(|index| u16::try_from(index).expect("few signers"))
            .collect();
        ConfirmationCertificate::from_signed_messages_and_indices(signed, signers)
            .expect("aggregation succeeds")
    }

    fn public_keys(key_pairs: &[ProtocolKeyPair]) -> Vec<PublicKey> {
        key_pairs
            .iter()
            .map(|key_pair| key_pair.public().clone())
            .collect()
    }

    #[test]
    fn verifies_valid_certificate_and_returns_message() {
        let key_pairs = key_pairs(4);
        let blob_id = BlobId([7; 32]);
        let certificate = certificate(&key_pairs, blob_id);

        let confirmation = certificate
            .verify_signature_and_get_message(&public_keys(&key_pairs))
            .expect("valid certificate");
        assert_eq!(confirmation.as_ref().epoch(), 3);
        assert_eq!(confirmation.as_ref().contents().blob_id, blob_id);
    }

    #[test]
    fn rejects_wrong_public_keys() {
        let key_pairs = key_pairs(4);
        let certificate = certificate(&key_pairs, BlobId([7; 32]));

        let mut wrong_keys = public_keys(&key_pairs);
        wrong_keys[3] = ProtocolKeyPair::generate_with_rng(&mut StdRng::seed_from_u64(99))
            .public()
            .clone();
        assert!(matches!(
            certificate.verify_signature_and_get_message(&wrong_keys),
            Err(CertificateVerificationError::InvalidSignature(_))
        ));
    }

    #[test]
    fn rejects_signer_list_that_claims_an_extra_signer() {
        // Three nodes sign, but the certificate claims a fourth signer: the aggregate signature
        // does not cover the fourth key, so verification must fail.
        let key_pairs = key_pairs(4);
        let mut certificate = certificate(&key_pairs[..3], BlobId([7; 32]));
        certificate.signers.push(3);

        assert!(matches!(
            certificate.verify_signature_and_get_message(&public_keys(&key_pairs)),
            Err(CertificateVerificationError::InvalidSignature(_))
        ));
        assert!(matches!(
            certificate.verify_signature_and_get_message(&public_keys(&key_pairs[..3])),
            Err(CertificateVerificationError::SignerCountMismatch { .. })
        ));
    }
}
