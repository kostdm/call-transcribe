import { Controller, Delete, Get, Param, Post, Query, Req, Res } from '@nestjs/common';
import type { IncomingMessage, ServerResponse } from 'node:http';
import { proxyAudio, proxyJob } from './proxy';

@Controller()
export class ApiController {
  @Get('health')
  health(): { status: string } {
    return { status: 'ok' };
  }

  @Post('transcriptions')
  async transcribe(
    @Req() request: IncomingMessage,
    @Res() response: ServerResponse,
  ): Promise<void> {
    await proxyAudio(request, response);
  }

  @Get('transcriptions/:id')
  async getTranscription(@Param('id') id: string, @Query('after') after: string | undefined, @Res() response: ServerResponse): Promise<void> {
    await proxyJob('GET', id, response, after);
  }

  @Delete('transcriptions/:id')
  async deleteTranscription(@Param('id') id: string, @Res() response: ServerResponse): Promise<void> {
    await proxyJob('DELETE', id, response);
  }
}
