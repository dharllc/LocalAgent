'use strict';
const { app, dialog } = require('electron');
const { start } = require('./application.cjs');
start().catch(() => {
  dialog.showErrorBox(
    'LocalAgent could not start',
    'The local app service or database could not be opened. Your saved chats remain in Application Support.'
  );
  app.exit(1);
});
