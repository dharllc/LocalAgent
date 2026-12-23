import type { Block } from '../../renderer/src/surfaces/chat/types';

export function parse(source: string, streaming?: boolean): Block[];
export function htmlText(source: string): Block[];
