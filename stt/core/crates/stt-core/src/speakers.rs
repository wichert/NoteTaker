//! Who speaks when.
//!
//! - **Live labels**, while recording: each final utterance is cut into windows of a few seconds,
//!   the host computes a voice embedding per window ([`Output::RunEmbedding`](crate::Output)), and
//!   [`OnlineSpeakers`] matches it against the voices heard so far.
//! - **Final labels**, once all audio is in: the host clusters the whole recording at once
//!   ([`Output::RunDiarization`](crate::Output)) and returns speaker turns. They are matched to the
//!   live labels ([`match_labels`]) so a speaker keeps the number shown while recording.
//! - **Words** take the speaker whose turn overlaps them most; sentences split where the speaker
//!   changes ([`assign_words`]).

use crate::{Sentence, Word};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;

/// A stretch of audio the host's diarization gives to one speaker. Times in seconds. `speaker`
/// is the host's own cluster number; the core renumbers it.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct SpeakerTurn {
    pub start: f64,
    pub end: f64,
    pub speaker: u32,
}

/// A speaker in a transcript: shown as "Spreker {id}" until named.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct Speaker {
    pub id: u32,
    #[serde(default)]
    pub name: Option<String>,
}

/// A voice heard so far: the sum of its window embeddings (normalized) and how many there were.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct SpeakerCentroid {
    pub id: u32,
    pub sum: Vec<f32>,
    pub count: u32,
}

fn normalized(v: &[f32]) -> Option<Vec<f32>> {
    let norm = v.iter().map(|x| x * x).sum::<f32>().sqrt();
    (norm > 1e-6 && norm.is_finite()).then(|| v.iter().map(|x| x / norm).collect())
}

fn cosine(a: &[f32], unit_b: &[f32]) -> f32 {
    let norm = a.iter().map(|x| x * x).sum::<f32>().sqrt();
    if norm <= 1e-6 || a.len() != unit_b.len() {
        return -1.0;
    }
    a.iter().zip(unit_b).map(|(x, y)| x * y).sum::<f32>() / norm
}

/// Online clustering of voice embeddings, in the order the windows were spoken.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct OnlineSpeakers {
    pub centroids: Vec<SpeakerCentroid>,
}

impl OnlineSpeakers {
    /// The speaker for one window. A window too short to trust (`can_start_new` false) joins the
    /// closest voice; otherwise one below `threshold` cosine similarity starts a new speaker.
    /// Returns `None` for an empty or invalid embedding.
    pub fn assign(
        &mut self,
        embedding: &[f32],
        threshold: f32,
        can_start_new: bool,
    ) -> Option<u32> {
        let unit = normalized(embedding)?;
        let best = self
            .centroids
            .iter_mut()
            .filter(|c| c.sum.len() == unit.len())
            .map(|c| (cosine(&c.sum, &unit), c))
            .max_by(|a, b| a.0.total_cmp(&b.0));
        match best {
            Some((sim, c)) if sim >= threshold || !can_start_new => {
                for (s, x) in c.sum.iter_mut().zip(&unit) {
                    *s += x;
                }
                c.count += 1;
                Some(c.id)
            }
            _ => {
                let id = self.centroids.iter().map(|c| c.id).max().unwrap_or(0) + 1;
                self.centroids.push(SpeakerCentroid {
                    id,
                    sum: unit,
                    count: 1,
                });
                Some(id)
            }
        }
    }
}

/// Splits `[start, end)` (samples) into windows of about `window` samples for embedding.
pub fn windows(start: u64, end: u64, window: u64) -> Vec<(u64, u64)> {
    let len = end.saturating_sub(start);
    if len == 0 || window == 0 {
        return Vec::new();
    }
    let n = ((len as f64 / window as f64).round() as u64).max(1);
    (0..n)
        .map(|i| (start + len * i / n, start + len * (i + 1) / n))
        .collect()
}

fn overlap(a: (f64, f64), b: (f64, f64)) -> f64 {
    (a.1.min(b.1) - a.0.max(b.0)).max(0.0)
}

/// The speaker of a stretch `[start, end)`: most overlap with `turns`, else the nearest turn.
pub fn speaker_at(turns: &[SpeakerTurn], start: f64, end: f64) -> Option<u32> {
    let mut by_speaker: HashMap<u32, f64> = HashMap::new();
    for t in turns {
        let o = overlap((start, end), (t.start, t.end));
        if o > 0.0 {
            *by_speaker.entry(t.speaker).or_default() += o;
        }
    }
    if let Some((s, _)) = by_speaker
        .into_iter()
        .max_by(|a, b| a.1.total_cmp(&b.1).then(b.0.cmp(&a.0)))
    {
        return Some(s);
    }
    let mid = (start + end) / 2.0;
    turns
        .iter()
        .map(|t| {
            let d = if mid < t.start {
                t.start - mid
            } else {
                (mid - t.end).max(0.0)
            };
            (d, t.speaker)
        })
        .min_by(|a, b| a.0.total_cmp(&b.0))
        .map(|(_, s)| s)
}

/// Gives every word a speaker with `speaker_of(word)` and splits sentences where it changes.
/// A word without a speaker keeps the one before it (or after it, at the start).
pub fn assign_words(
    sentences: Vec<Sentence>,
    mut speaker_of: impl FnMut(&Word) -> Option<u32>,
) -> Vec<Sentence> {
    let mut out = Vec::new();
    for sentence in sentences {
        let raw: Vec<Option<u32>> = sentence.words.iter().map(&mut speaker_of).collect();
        let mut filled = raw.clone();
        let mut last = None;
        for s in filled.iter_mut() {
            if s.is_none() {
                *s = last;
            }
            last = *s;
        }
        let mut next = None;
        for s in filled.iter_mut().rev() {
            if s.is_none() {
                *s = next;
            }
            next = *s;
        }
        if sentence.words.is_empty() {
            out.push(sentence);
            continue;
        }
        let mut words = sentence.words.into_iter().zip(filled).peekable();
        while let Some((w, s)) = words.next() {
            let mut run = vec![w];
            while let Some((_, s2)) = words.peek() {
                if *s2 != s {
                    break;
                }
                run.push(words.next().expect("peeked").0);
            }
            let mut part = crate::text::make_sentence(run);
            part.speaker = s;
            out.push(part);
        }
    }
    out
}

/// Maps the final clusters to speaker numbers. A cluster that overlaps a live speaker most (one
/// to one, most overlap in total) keeps that live number; the others get the lowest free numbers
/// in order of first appearance. `live` holds stretches with their live speaker.
/// New numbers 1, 2, 3… for the speakers in `spoken` (start time, speaker), in the order in
/// which they first speak.
pub fn renumber(spoken: impl IntoIterator<Item = (f64, u32)>) -> HashMap<u32, u32> {
    let mut spoken: Vec<(f64, u32)> = spoken.into_iter().collect();
    spoken.sort_by(|a, b| a.0.total_cmp(&b.0));
    let mut map = HashMap::new();
    for (_, id) in spoken {
        let next = map.len() as u32 + 1;
        map.entry(id).or_insert(next);
    }
    map
}

pub fn match_labels(turns: &[SpeakerTurn], live: &[(f64, f64, u32)]) -> HashMap<u32, u32> {
    let mut clusters: Vec<u32> = Vec::new();
    let mut sorted: Vec<&SpeakerTurn> = turns.iter().collect();
    sorted.sort_by(|a, b| a.start.total_cmp(&b.start));
    for t in &sorted {
        if !clusters.contains(&t.speaker) {
            clusters.push(t.speaker);
        }
    }
    let mut live_ids: Vec<u32> = live.iter().map(|l| l.2).collect();
    live_ids.sort_unstable();
    live_ids.dedup();
    let mut weights = vec![vec![0.0; live_ids.len()]; clusters.len()];
    for t in turns {
        let i = clusters
            .iter()
            .position(|c| *c == t.speaker)
            .expect("listed");
        for l in live {
            let j = live_ids.iter().position(|x| *x == l.2).expect("listed");
            weights[i][j] += overlap((t.start, t.end), (l.0, l.1));
        }
    }
    let assignment = max_weight_matching(&weights);
    let mut map = HashMap::new();
    for (i, j) in assignment.iter().enumerate() {
        if let Some(j) = j {
            if weights[i][*j] > 0.0 {
                map.insert(clusters[i], live_ids[*j]);
            }
        }
    }
    let mut used: Vec<u32> = map.values().copied().collect();
    for c in &clusters {
        if !map.contains_key(c) {
            let mut id = 1;
            while used.contains(&id) {
                id += 1;
            }
            used.push(id);
            map.insert(*c, id);
        }
    }
    map
}

/// The one-to-one assignment of rows to columns with the most total weight (Hungarian method).
/// `result[row]` is its column, or `None` when there are more rows than columns.
pub fn max_weight_matching(weights: &[Vec<f64>]) -> Vec<Option<usize>> {
    let rows = weights.len();
    let cols = weights.first().map_or(0, |r| r.len());
    if rows == 0 || cols == 0 {
        return vec![None; rows];
    }
    // Square cost matrix (minimize -weight), padded with zeros.
    let n = rows.max(cols);
    let max = weights.iter().flatten().copied().fold(0.0, f64::max);
    let cost = |i: usize, j: usize| -> f64 {
        if i < rows && j < cols {
            max - weights[i][j]
        } else {
            max
        }
    };
    // Classic O(n^3) potentials-based Hungarian algorithm, 1-based.
    let inf = f64::INFINITY;
    let (mut u, mut v) = (vec![0.0; n + 1], vec![0.0; n + 1]);
    let (mut p, mut way) = (vec![0usize; n + 1], vec![0usize; n + 1]);
    for i in 1..=n {
        p[0] = i;
        let mut j0 = 0;
        let mut minv = vec![inf; n + 1];
        let mut used = vec![false; n + 1];
        loop {
            used[j0] = true;
            let i0 = p[j0];
            let mut delta = inf;
            let mut j1 = 0;
            for j in 1..=n {
                if !used[j] {
                    let cur = cost(i0 - 1, j - 1) - u[i0] - v[j];
                    if cur < minv[j] {
                        minv[j] = cur;
                        way[j] = j0;
                    }
                    if minv[j] < delta {
                        delta = minv[j];
                        j1 = j;
                    }
                }
            }
            for j in 0..=n {
                if used[j] {
                    u[p[j]] += delta;
                    v[j] -= delta;
                } else {
                    minv[j] -= delta;
                }
            }
            j0 = j1;
            if p[j0] == 0 {
                break;
            }
        }
        loop {
            let j1 = way[j0];
            p[j0] = p[j1];
            j0 = j1;
            if j0 == 0 {
                break;
            }
        }
    }
    let mut result = vec![None; rows];
    for (j, &i) in p.iter().enumerate().skip(1) {
        if i >= 1 && i <= rows && j <= cols {
            result[i - 1] = Some(j - 1);
        }
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::transcript::tests::sentence;

    #[test]
    fn renumbering_follows_who_speaks_first() {
        let map = renumber([(9.0, 4), (0.0, 1), (3.0, 6), (5.0, 1), (7.5, 4), (2.0, 6)]);
        assert_eq!(map, HashMap::from([(1, 1), (6, 2), (4, 3)]));
        assert!(renumber([]).is_empty());
    }

    #[test]
    fn similar_voices_join_and_different_ones_start_new_speakers() {
        let mut s = OnlineSpeakers::default();
        assert_eq!(s.assign(&[1.0, 0.0, 0.0], 0.6, true), Some(1));
        assert_eq!(s.assign(&[0.9, 0.1, 0.0], 0.6, true), Some(1));
        assert_eq!(s.assign(&[0.0, 1.0, 0.0], 0.6, true), Some(2));
        // Too short to start a third voice: joins the closest.
        assert_eq!(s.assign(&[0.1, 0.0, 1.0], 0.6, false), Some(1));
        assert_eq!(s.assign(&[0.0, 0.1, 1.0], 0.6, true), Some(3));
        assert_eq!(s.assign(&[], 0.6, true), None);
        assert_eq!(s.assign(&[0.0, 0.0, 0.0], 0.6, true), None);
        assert_eq!(s.centroids.iter().map(|c| c.count).sum::<u32>(), 5);
    }

    #[test]
    fn windows_tile_the_range_evenly() {
        assert_eq!(windows(0, 100, 30), vec![(0, 33), (33, 66), (66, 100)]);
        assert_eq!(windows(10, 20, 30), vec![(10, 20)]);
        assert_eq!(windows(5, 5, 30), vec![]);
    }

    #[test]
    fn speaker_at_takes_most_overlap_then_nearest() {
        let turns = vec![
            SpeakerTurn {
                start: 0.0,
                end: 2.0,
                speaker: 7,
            },
            SpeakerTurn {
                start: 2.0,
                end: 5.0,
                speaker: 3,
            },
        ];
        assert_eq!(speaker_at(&turns, 1.5, 2.2), Some(7));
        assert_eq!(speaker_at(&turns, 1.9, 3.0), Some(3));
        assert_eq!(speaker_at(&turns, 6.0, 6.5), Some(3));
        assert_eq!(speaker_at(&[], 0.0, 1.0), None);
    }

    #[test]
    fn sentences_split_where_the_speaker_changes() {
        // "Ja dat klopt. Nee hoor." with the speaker changing after "Ja".
        let s = vec![
            sentence("Ja dat klopt.", 0.0, 3.0),
            sentence("Nee hoor.", 3.0, 4.0),
        ];
        let out = assign_words(s, |w| {
            Some(if w.start < 1.0 || w.start >= 3.0 {
                1
            } else {
                2
            })
        });
        let got: Vec<(String, Option<u32>)> =
            out.iter().map(|s| (s.text.clone(), s.speaker)).collect();
        assert_eq!(
            got,
            vec![
                ("Ja".into(), Some(1)),
                ("dat klopt.".into(), Some(2)),
                ("Nee hoor.".into(), Some(1))
            ]
        );
        assert_eq!((out[1].start, out[1].end), (1.0, 3.0));
        // Words without a speaker take their neighbour's.
        let out = assign_words(vec![sentence("a b c", 0.0, 3.0)], |w| {
            (w.text == "b").then_some(4)
        });
        assert_eq!(out.len(), 1);
        assert_eq!(out[0].speaker, Some(4));
    }

    #[test]
    fn hungarian_finds_the_best_total() {
        // Greedy would take (0,0)=10 and then (1,1)=1; the best total is 9+8.
        let w = vec![vec![10.0, 9.0], vec![8.0, 1.0]];
        assert_eq!(max_weight_matching(&w), vec![Some(1), Some(0)]);
        // More rows than columns: one row stays unmatched.
        let w = vec![vec![1.0], vec![5.0], vec![2.0]];
        assert_eq!(max_weight_matching(&w), vec![None, Some(0), None]);
        assert_eq!(max_weight_matching(&[]), vec![]);
    }

    #[test]
    fn final_clusters_keep_live_numbers() {
        // Live: speaker 2 then 1. Final: cluster 10 = live 2, cluster 20 = live 1, and a new
        // cluster 30 nobody heard live.
        let live = vec![(0.0, 10.0, 2), (10.0, 20.0, 1)];
        let turns = vec![
            SpeakerTurn {
                start: 0.0,
                end: 9.0,
                speaker: 10,
            },
            SpeakerTurn {
                start: 9.0,
                end: 20.0,
                speaker: 20,
            },
            SpeakerTurn {
                start: 20.0,
                end: 25.0,
                speaker: 30,
            },
        ];
        let map = match_labels(&turns, &live);
        assert_eq!((map[&10], map[&20], map[&30]), (2, 1, 3));
        // Without live labels: numbered by first appearance.
        let map = match_labels(&turns, &[]);
        assert_eq!((map[&10], map[&20], map[&30]), (1, 2, 3));
    }
}
