//! wasm-bindgen surface for the browser and Node. Objects cross as plain JS values.

use serde::Serialize;
use stt_core::{
    AsrResult, Checkpoint, Core, CoreConfig, ExportFormat, Segment, SpokenLanguage, Term,
    Transcript,
};
use wasm_bindgen::prelude::*;

fn to_js<T: Serialize>(v: &T) -> JsValue {
    v.serialize(&serde_wasm_bindgen::Serializer::json_compatible())
        .expect("serializable")
}

#[wasm_bindgen]
pub struct WasmCore(Core);

#[wasm_bindgen]
impl WasmCore {
    /// `config` is optional; missing means the defaults.
    #[wasm_bindgen(constructor)]
    pub fn new(config: JsValue) -> Result<WasmCore, JsError> {
        let cfg: CoreConfig = if config.is_undefined() || config.is_null() {
            CoreConfig::default()
        } else {
            serde_wasm_bindgen::from_value(config)?
        };
        Ok(WasmCore(Core::new(cfg)))
    }

    /// Continues from a stored checkpoint with the segments that were final by then.
    pub fn resume(
        config: JsValue,
        checkpoint: JsValue,
        segments: JsValue,
    ) -> Result<WasmCore, JsError> {
        let cfg: CoreConfig = serde_wasm_bindgen::from_value(config)?;
        let checkpoint: Checkpoint = serde_wasm_bindgen::from_value(checkpoint)?;
        let segments: Vec<Segment> = serde_wasm_bindgen::from_value(segments)?;
        Ok(WasmCore(Core::resume(cfg, &checkpoint, segments)))
    }

    #[wasm_bindgen(js_name = cancelLive)]
    pub fn cancel_live(&mut self, job_id: f64) -> bool {
        self.0.cancel_live(job_id as u64)
    }

    pub fn checkpoint(&self) -> JsValue {
        to_js(&self.0.checkpoint())
    }

    #[wasm_bindgen(js_name = pushAudio)]
    pub fn push_audio(&mut self, samples: &[f32]) -> JsValue {
        to_js(&self.0.push_audio(samples))
    }

    #[wasm_bindgen(js_name = submitAsr)]
    pub fn submit_asr(&mut self, job_id: f64, result: JsValue) -> Result<JsValue, JsError> {
        let result: AsrResult = serde_wasm_bindgen::from_value(result)?;
        Ok(to_js(&self.0.submit_asr(job_id as u64, result)))
    }

    /// `embeddings`: one array of numbers per window of the embedding job.
    #[wasm_bindgen(js_name = submitEmbedding)]
    pub fn submit_embedding(
        &mut self,
        job_id: f64,
        embeddings: JsValue,
    ) -> Result<JsValue, JsError> {
        let embeddings: Vec<Vec<f32>> = serde_wasm_bindgen::from_value(embeddings)?;
        Ok(to_js(&self.0.submit_embedding(job_id as u64, embeddings)))
    }

    /// `turns`: `[{start, end, speaker}]`, seconds and the host's speaker numbers.
    #[wasm_bindgen(js_name = submitDiarization)]
    pub fn submit_diarization(&mut self, job_id: f64, turns: JsValue) -> Result<JsValue, JsError> {
        let turns: Vec<stt_core::SpeakerTurn> = serde_wasm_bindgen::from_value(turns)?;
        Ok(to_js(&self.0.submit_diarization(job_id as u64, turns)))
    }

    #[wasm_bindgen(js_name = submitVad)]
    pub fn submit_vad(&mut self, job_id: f64, probabilities: Vec<f32>) -> JsValue {
        to_js(&self.0.submit_vad(job_id as u64, probabilities))
    }

    /// `pieces[id]` is the text of token `id` of the ASR model, so word-list terms can be scored
    /// (`submitScores`), not only spelled.
    #[wasm_bindgen(js_name = setTokenPieces)]
    pub fn set_token_pieces(&mut self, pieces: Vec<String>) {
        self.0.set_token_pieces(pieces)
    }

    /// `scores`: per candidate of the scoring job, one `{emit, blank}` per sequence.
    #[wasm_bindgen(js_name = submitScores)]
    pub fn submit_scores(&mut self, job_id: f64, scores: JsValue) -> Result<JsValue, JsError> {
        let scores: Vec<Vec<stt_core::SequenceScores>> = serde_wasm_bindgen::from_value(scores)?;
        Ok(to_js(&self.0.submit_scores(job_id as u64, scores)))
    }

    /// Replaces the word list (`[{text, alternatives}]`) for final results handled from now on.
    #[wasm_bindgen(js_name = setVocabulary)]
    pub fn set_vocabulary(&mut self, terms: JsValue) -> Result<(), JsError> {
        let terms: Vec<Term> = serde_wasm_bindgen::from_value(terms)?;
        self.0.set_vocabulary(terms);
        Ok(())
    }

    /// The word-list terms in use now: `[{term, from_segment, until_segment?}]`.
    pub fn vocabulary(&self) -> JsValue {
        to_js(&self.0.vocabulary())
    }

    pub fn finish(&mut self) -> JsValue {
        to_js(&self.0.finish())
    }

    pub fn transcript(&self) -> JsValue {
        to_js(&self.0.transcript())
    }
}

#[wasm_bindgen(js_name = liveConfig)]
pub fn live_config() -> JsValue {
    to_js(&CoreConfig::live())
}

#[wasm_bindgen(js_name = importConfig)]
pub fn import_config() -> JsValue {
    to_js(&CoreConfig::import())
}

/// `format`: "text", "markdown", "srt", "web_vtt" or "json". `speakerLabel` names unnamed
/// speakers, e.g. "Spreker {}".
#[wasm_bindgen(js_name = exportTranscript)]
pub fn export_transcript(
    transcript: JsValue,
    format: JsValue,
    title: &str,
    speaker_label: &str,
) -> Result<String, JsError> {
    let t: Transcript = serde_wasm_bindgen::from_value(transcript)?;
    let f: ExportFormat = serde_wasm_bindgen::from_value(format)?;
    Ok(stt_core::export(&t, f, title, speaker_label))
}

#[wasm_bindgen(js_name = transcriptParagraphs)]
pub fn transcript_paragraphs(transcript: JsValue) -> Result<JsValue, JsError> {
    let t: Transcript = serde_wasm_bindgen::from_value(transcript)?;
    Ok(to_js(&t.paragraphs()))
}

#[wasm_bindgen(js_name = defaultConfig)]
pub fn default_config() -> JsValue {
    to_js(&CoreConfig::default())
}

#[wasm_bindgen(js_name = syntheticAudio)]
pub fn synthetic_audio(seconds: u32, seed: u32) -> Vec<f32> {
    stt_core::synth::synthetic_audio(seconds, seed as u64)
}

#[wasm_bindgen(js_name = fakeAsr)]
pub fn fake_asr(num_samples: f64) -> JsValue {
    to_js(&stt_core::synth::fake_asr(num_samples as u64))
}

/// The names and terms in a document's text by the rules (ADR 0010 section 4), ranked:
/// `[{text, count, reason, heading}]`. `pieces[id]` is the text of token `id` of the ASR model
/// (empty: the pieces rule is off); `language` is "nl" (the default) or "en".
#[wasm_bindgen(js_name = termsFromText)]
pub fn terms_from_text(
    text: String,
    pieces: Vec<String>,
    language: JsValue,
) -> Result<JsValue, JsError> {
    let language: SpokenLanguage = if language.is_undefined() || language.is_null() {
        SpokenLanguage::default()
    } else {
        serde_wasm_bindgen::from_value(language)?
    };
    let pieces = stt_core::vocabulary::Pieces::new(&pieces);
    Ok(to_js(&stt_core::glossary::terms_from_text(
        &text, &pieces, language,
    )))
}
