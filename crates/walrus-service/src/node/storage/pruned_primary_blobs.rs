// Copyright (c) Walrus Foundation
// SPDX-License-Identifier: Apache-2.0

//! Durable table of blobs whose primary slivers were pruned by this node.
//!
//! Part of the experimental "keep secondaries" (KS) post-dissemination pruning. Once a node has
//! verified a certificate showing that *every* shard confirmed storage of a blob, it may drop its
//! primary slivers for that blob and keep only the secondary slivers, which form a
//! `(2f+1, n)` MDS code on their own.
//!
//! A record is written **before** any primary sliver is deleted, so that after a crash the node
//! never mistakes a pruned blob for an incompletely stored one (which would make it re-fetch the
//! pruned primaries through blob sync). Records are deleted together with the blob's data.

use std::sync::Arc;

use rocksdb::Options;
use serde::{Deserialize, Serialize};
use typed_store::{
    Map,
    TypedStoreError,
    rocks::{DBBatch, DBMap, ReadWriteOptions, RocksDB},
};
use walrus_core::{BlobId, Epoch};

use super::{DatabaseTableOptionsFactory, constants::pruned_primary_blobs_cf_name};

/// A record stating that the primary slivers of a blob were pruned.
// Important: this enum is committed to database. Only extend it with new variants.
#[derive(Eq, PartialEq, Debug, Clone, Deserialize, Serialize)]
pub(crate) enum PrunedPrimaryBlob {
    V1(PrunedPrimaryBlobV1),
}

impl PrunedPrimaryBlob {
    /// Creates a `V1` record.
    pub fn new(certificate_epoch: Epoch) -> Self {
        Self::V1(PrunedPrimaryBlobV1 { certificate_epoch })
    }

    /// The epoch of the full-dissemination certificate that triggered the pruning.
    #[cfg(test)]
    pub fn certificate_epoch(&self) -> Epoch {
        match self {
            PrunedPrimaryBlob::V1(v1) => v1.certificate_epoch,
        }
    }
}

#[derive(Eq, PartialEq, Debug, Clone, Deserialize, Serialize)]
pub(crate) struct PrunedPrimaryBlobV1 {
    certificate_epoch: Epoch,
}

#[derive(Debug, Clone)]
pub(super) struct PrunedPrimaryBlobsTable {
    inner: DBMap<BlobId, PrunedPrimaryBlob>,
}

impl PrunedPrimaryBlobsTable {
    pub fn reopen(database: &Arc<RocksDB>) -> Result<Self, TypedStoreError> {
        Ok(Self {
            inner: DBMap::reopen(
                database,
                Some(pruned_primary_blobs_cf_name()),
                &ReadWriteOptions::default(),
                false,
            )?,
        })
    }

    pub fn options(db_table_opts_factory: &DatabaseTableOptionsFactory) -> (&'static str, Options) {
        (
            pruned_primary_blobs_cf_name(),
            db_table_opts_factory.pruned_primary_blobs(),
        )
    }

    /// Inserts (or overwrites) the record for `blob_id`.
    pub fn insert(
        &self,
        blob_id: &BlobId,
        record: &PrunedPrimaryBlob,
    ) -> Result<(), TypedStoreError> {
        self.inner.insert(blob_id, record)
    }

    /// Returns the record for `blob_id`, if any.
    #[cfg(test)]
    pub fn get(&self, blob_id: &BlobId) -> Result<Option<PrunedPrimaryBlob>, TypedStoreError> {
        self.inner.get(blob_id)
    }

    /// Returns true if the primary slivers of `blob_id` were pruned.
    pub fn contains(&self, blob_id: &BlobId) -> Result<bool, TypedStoreError> {
        self.inner.contains_key(blob_id)
    }

    /// Adds the deletion of the record for `blob_id` to `batch`.
    pub fn delete_in_batch(
        &self,
        batch: &mut DBBatch,
        blob_id: &BlobId,
    ) -> Result<(), TypedStoreError> {
        batch.delete_batch(&self.inner, std::iter::once(blob_id))?;
        Ok(())
    }

    /// Returns the column family handle, for use in optimistic transactions.
    pub fn cf(&self) -> Result<Arc<rocksdb::BoundColumnFamily<'_>>, TypedStoreError> {
        self.inner.cf()
    }
}
