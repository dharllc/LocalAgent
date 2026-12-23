'use strict';

// Fixtures for what the chat window draws beside the transcript: this chat's generation
// settings, as the `chatSettings` command and the snapshot carry them
// (electron/Bridge/ChatPanels.swift).

const help = {
  maxTokens:
    'Stops a response after this many tokens. With no limit, a model that never ends its answer keeps going until the context is full or you press Stop.',
  temperature: 'How much chance is in each word choice. 0 always picks the most likely word.',
  topP: 'Chooses only among the most likely words that together reach this probability. 1 turns it off.',
  repetitionPenalty: 'Makes words that were just used less likely. 1 changes nothing.',
  contextWindow: 'How much of the conversation the model keeps in memory. Lower it to save memory.',
  seed: 'A fixed seed gives the same response to the same conversation. It has no effect at temperature 0.',
};

const inherited = { sourceLabel: 'App default', overridden: false };

/** A chat with nothing of its own. Pass rows by id to say what the chat sets. */
function chatSettings(rows = {}, systemPrompt = {}) {
  const settings = [
    { id: 'maxTokens', title: 'Max response tokens', valueLabel: 'No limit', control: 'optionalInteger', on: false, canTurnOn: true, unit: 'tokens', value: 2048, min: 1 },
    { id: 'temperature', title: 'Temperature', valueLabel: '0.70', control: 'slider', value: 0.7, min: 0, max: 2, step: 0.01 },
    { id: 'topP', title: 'Top-p', valueLabel: '0.95', control: 'slider', value: 0.95, min: 0, max: 1, step: 0.01 },
    { id: 'repetitionPenalty', title: 'Repetition penalty', valueLabel: 'Off', control: 'optionalSlider', on: false, canTurnOn: true, value: 1.1, min: 1, max: 2, step: 0.01 },
    { id: 'contextWindow', title: 'Context window', valueLabel: 'Model maximum', control: 'optionalInteger', on: false, canTurnOn: true, unit: 'tokens', value: 4096, min: 512 },
    { id: 'seed', title: 'Seed', valueLabel: 'Random', control: 'optionalSeed', on: false, canTurnOn: true, value: '42' },
  ].map((row) => ({ ...row, ...inherited, help: help[row.id], ...rows[row.id] }));
  const prompt = {
    text: '',
    placeholder: 'No system prompt',
    off: false,
    canTurnOff: true,
    offLabel: 'No system prompt',
    overridden: false,
    status: 'No system prompt.',
    ...systemPrompt,
  };
  return {
    systemPrompt: prompt,
    settings,
    canResetAll: prompt.overridden || settings.some((row) => row.overridden),
  };
}

const own = { sourceLabel: 'This chat', overridden: true };

module.exports = { chatSettings, own };
