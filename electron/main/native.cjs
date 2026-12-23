'use strict';

const path = require('node:path');

class NativeApp {
  #module;
  #pending = new Map();
  #sequence = 0;

  constructor(resources, onEvent) {
    this.#module = require(path.join(resources, 'LocalAgent.node'));
    this.#module.listen((json) => {
      const message = JSON.parse(json);
      if (message.event) {
        onEvent(message.event, message.payload);
        return;
      }
      const waiter = this.#pending.get(message.id);
      if (!waiter) return;
      this.#pending.delete(message.id);
      if (message.error) waiter.reject(new Error(message.error));
      else waiter.resolve(message.value);
    });
  }

  request(command, args = {}, window = '') {
    const id = ++this.#sequence;
    return new Promise((resolve, reject) => {
      this.#pending.set(id, { resolve, reject });
      try {
        this.#module.request(JSON.stringify({ id, command, args, window }));
      } catch (error) {
        this.#pending.delete(id);
        reject(error);
      }
    });
  }
}

module.exports = { NativeApp };
