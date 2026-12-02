'use client';

import { ChangeEvent, DragEvent, useCallback, useEffect, useRef, useState } from 'react';
import Alert from '@mui/material/Alert';
import AlertTitle from '@mui/material/AlertTitle';
import Box from '@mui/material/Box';
import Button from '@mui/material/Button';
import ButtonBase from '@mui/material/ButtonBase';
import Card from '@mui/material/Card';
import CardContent from '@mui/material/CardContent';
import Chip from '@mui/material/Chip';
import CircularProgress from '@mui/material/CircularProgress';
import Container from '@mui/material/Container';
import FormControl from '@mui/material/FormControl';
import FormControlLabel from '@mui/material/FormControlLabel';
import FormLabel from '@mui/material/FormLabel';
import IconButton from '@mui/material/IconButton';
import LinearProgress from '@mui/material/LinearProgress';
import Radio from '@mui/material/Radio';
import RadioGroup from '@mui/material/RadioGroup';
import Slider from '@mui/material/Slider';
import Stack from '@mui/material/Stack';
import Switch from '@mui/material/Switch';
import ToggleButton from '@mui/material/ToggleButton';
import ToggleButtonGroup from '@mui/material/ToggleButtonGroup';
import Typography from '@mui/material/Typography';
import AudioFileOutlinedIcon from '@mui/icons-material/AudioFileOutlined';
import CloudUploadOutlinedIcon from '@mui/icons-material/CloudUploadOutlined';
import ForumOutlinedIcon from '@mui/icons-material/ForumOutlined';
import PauseIcon from '@mui/icons-material/Pause';
import PlayArrowIcon from '@mui/icons-material/PlayArrow';
import ShieldOutlinedIcon from '@mui/icons-material/ShieldOutlined';

type Channel = 'operator' | 'client';
type Segment = { type: 'segment'; channel: Channel; start: number; end: number; text: string };
type Event = Segment | { type: 'progress'; processedSeconds: number; totalSeconds: number } | { type: 'done' } | { type: 'error'; message: string };
type Status = 'idle' | 'uploading' | 'queued' | 'processing' | 'done' | 'error';
type JobStatus = 'queued' | 'running' | 'succeeded' | 'failed' | 'cancelled';
type AudioMode = 'auto' | 'mono' | 'stereo-mono' | 'stereo-split';
const MAX_FILE_SIZE = 250 * 1024 * 1024;

const MODES: { value: AudioMode; label: string; hint: string }[] = [
  { value: 'auto', label: 'Detect automatically', hint: 'Recommended if you are not sure' },
  { value: 'mono', label: 'Mono', hint: 'One track; speakers are told apart by voice and pauses' },
  { value: 'stereo-mono', label: 'Stereo · one channel', hint: 'Same conversation in both tracks; speakers are told apart by voice and pauses' },
  { value: 'stereo-split', label: 'Stereo · split channels', hint: 'Each participant has their own track' },
];

const MONO_FONT = '"SF Mono", ui-monospace, Menlo, Consolas, monospace';

const formatTime = (seconds: number) => {
  const safe = Math.max(0, Math.floor(seconds));
  return `${Math.floor(safe / 60).toString().padStart(2, '0')}:${(safe % 60).toString().padStart(2, '0')}`;
};
const formatSize = (bytes: number) => bytes < 1_000_000 ? `${Math.max(1, Math.round(bytes / 1000))} KB` : `${(bytes / 1_000_000).toFixed(1)} MB`;

export default function Home() {
  const [file, setFile] = useState<File | null>(null);
  const [audioUrl, setAudioUrl] = useState('');
  const [segments, setSegments] = useState<Segment[]>([]);
  const [status, setStatus] = useState<Status>('idle');
  const [progress, setProgress] = useState({ processedSeconds: 0, totalSeconds: 0 });
  const [currentTime, setCurrentTime] = useState(0);
  const [duration, setDuration] = useState(0);
  const [isPlaying, setIsPlaying] = useState(false);
  const [error, setError] = useState('');
  const [dragging, setDragging] = useState(false);
  const [rolesSwapped, setRolesSwapped] = useState(false);
  const [audioMode, setAudioMode] = useState<AudioMode>('auto');
  const [operatorChannel, setOperatorChannel] = useState<'left' | 'right'>('left');
  const audioRef = useRef<HTMLAudioElement>(null);
  const controllerRef = useRef<AbortController | null>(null);
  const jobRef = useRef<string | null>(null);
  const cursorRef = useRef(0);
  const fileInputRef = useRef<HTMLInputElement>(null);

  const cancelJob = useCallback(() => {
    controllerRef.current?.abort(); controllerRef.current = null;
    const id = jobRef.current; jobRef.current = null;
    if (id) void fetch(`/api/transcriptions/${encodeURIComponent(id)}`, { method: 'DELETE', keepalive: true }).catch(() => {});
    setStatus('idle');
  }, []);
  const stopRequest = cancelJob;
  useEffect(() => () => { controllerRef.current?.abort(); const id = jobRef.current; if (id) void fetch(`/api/transcriptions/${encodeURIComponent(id)}`, { method: 'DELETE', keepalive: true }).catch(() => {}); }, []);

  const acceptFile = useCallback((next: File) => {
    if (next.size > MAX_FILE_SIZE) {
      stopRequest();
      setFile(null);
      setAudioUrl('');
      setSegments([]);
      setRolesSwapped(false);
      setError('File is too large. The maximum recording size is 250 MiB.');
      setStatus('error');
      return;
    }
    stopRequest();
    setFile(next); setSegments([]); setRolesSwapped(false); setError(''); setStatus('idle'); setProgress({ processedSeconds: 0, totalSeconds: 0 }); setCurrentTime(0); setDuration(0);
    setAudioUrl(URL.createObjectURL(next));
  }, [stopRequest]);
  useEffect(() => { return () => { if (audioUrl) URL.revokeObjectURL(audioUrl); }; }, [audioUrl]);

  const processFile = async () => {
    if (!file || status === 'uploading' || status === 'queued' || status === 'processing') return;
    const controller = new AbortController(); controllerRef.current = controller;
    setError(''); setSegments([]); setRolesSwapped(false); setProgress({ processedSeconds: 0, totalSeconds: 0 }); setStatus('uploading');
    try {
      const response = await fetch('/api/transcriptions', { method: 'POST', body: file, signal: controller.signal, headers: { 'Content-Type': 'application/octet-stream', 'X-Filename': encodeURIComponent(file.name), 'X-Audio-Mode': audioMode, 'X-Operator-Channel': operatorChannel } });
      if (controller.signal.aborted || controllerRef.current !== controller) return;
      if (!response.ok) {
        let detail = '';
        try { const payload = await response.json() as { detail?: unknown; error?: unknown }; if (controller.signal.aborted || controllerRef.current !== controller) return; const message = payload.detail ?? payload.error; if (typeof message === 'string') detail = message; } catch { /* The response may not be JSON. */ }
        throw new Error(response.status === 429 ? 'The processing queue is full. Please wait a moment and try again.' : response.status === 413 ? `File is too large to upload. The maximum size is 250 MiB.${detail ? ` ${detail}` : ''}` : response.status === 400 ? `The selected audio mode does not match this file. Check that mono or stereo is correct.${detail ? ` ${detail}` : ''}` : `Could not submit the recording (error ${response.status}).${detail ? ` ${detail}` : ''}`);
      }
      const created = await response.json() as { id: string; status: 'queued' };
      if (controller.signal.aborted || controllerRef.current !== controller) {
        if (typeof created?.id === 'string' && created.id) void fetch(`/api/transcriptions/${encodeURIComponent(created.id)}`, { method: 'DELETE', keepalive: true }).catch(() => {});
        return;
      }
      if (typeof created?.id !== 'string' || !created.id || created.status !== 'queued') throw new Error('The server returned an invalid job id. Please try again.');
      jobRef.current = created.id; cursorRef.current = 0; setStatus('queued');
      let terminal: JobStatus | null = null;
      let jobError = '';
      let terminalError = '';
      while (!terminal && !controller.signal.aborted) {
        const poll = await fetch(`/api/transcriptions/${encodeURIComponent(created.id)}?after=${cursorRef.current}`, { signal: controller.signal });
        if (controller.signal.aborted || controllerRef.current !== controller) return;
        if (poll.status === 404) throw new Error('The job was lost after the worker restarted. Please run the transcription again.');
        if (!poll.ok) throw new Error(`Could not check the queue (error ${poll.status}).`);
        const payload = await poll.json() as { status: JobStatus; queuePosition?: number; events: Event[]; nextCursor: number; hasMore: boolean; error?: string };
        if (controller.signal.aborted || controllerRef.current !== controller) return;
        if (typeof payload.error === 'string') terminalError = payload.error;
        setStatus(current => payload.status === 'queued' ? 'queued' : payload.status === 'running' ? 'processing' : current);
        if (payload.status === 'queued') setProgress({ processedSeconds: 0, totalSeconds: payload.queuePosition ?? 0 });
        for (const event of payload.events) {
          if (controller.signal.aborted || controllerRef.current !== controller) return;
          if (event.type === 'segment') setSegments(prev => [...prev, event].sort((a, b) => a.start - b.start));
          else if (event.type === 'progress') setProgress({ processedSeconds: event.processedSeconds, totalSeconds: event.totalSeconds });
          else if (event.type === 'error') jobError = event.message || 'Could not transcribe the recording.';
        }
        cursorRef.current = payload.nextCursor;
        if (!payload.hasMore && ['succeeded', 'failed', 'cancelled'].includes(payload.status)) terminal = payload.status;
        if (!terminal) await new Promise(resolve => setTimeout(resolve, 1500));
      }
      if (jobRef.current === created.id) jobRef.current = null;
      if (terminal === 'succeeded') setStatus('done');
      else if (terminal === 'failed') throw new Error(jobError || terminalError || 'Could not transcribe the recording.');
      else if (terminal === 'cancelled') setStatus('idle');
    } catch (cause) {
      if ((cause instanceof DOMException && cause.name === 'AbortError') || controller.signal.aborted || controllerRef.current !== controller) return;
      setError(cause instanceof Error ? cause.message : 'Something went wrong. Please try again.'); setStatus('error');
    } finally { if (controllerRef.current === controller) controllerRef.current = null; }
  };

  const onInput = (event: ChangeEvent<HTMLInputElement>) => { const selected = event.target.files?.[0]; if (selected) acceptFile(selected); event.target.value = ''; };
  const onDrop = (event: DragEvent<HTMLDivElement>) => { event.preventDefault(); setDragging(false); const dropped = event.dataTransfer.files[0]; if (dropped) acceptFile(dropped); };
  const seek = (time: number) => { if (audioRef.current) { audioRef.current.currentTime = time; setCurrentTime(time); void audioRef.current.play().catch(() => {}); } };
  const active = status === 'uploading' || status === 'queued' || status === 'processing';
  const percent = progress.totalSeconds > 0 ? Math.min(100, progress.processedSeconds / progress.totalSeconds * 100) : 0;
  const progressCaption = status === 'uploading' ? 'Uploading recording' : status === 'queued' ? 'Waiting in queue' : 'Processing audio';
  const progressDetail = status === 'queued' ? `Queue position: ${progress.totalSeconds || '…'}` : progress.totalSeconds ? `${formatTime(progress.processedSeconds)} / ${formatTime(progress.totalSeconds)}` : 'Connecting…';

  return (
    <Container maxWidth="md" sx={{ py: { xs: 3, sm: 5 } }}>
      <Stack component="header" direction={{ xs: 'column', sm: 'row' }} spacing={1.5} sx={{ mb: 4, alignItems: { sm: 'center' }, justifyContent: 'space-between' }}>
        <Box>
          <Typography variant="h5" component="h1">Call Transcribe</Typography>
          <Typography variant="body2" color="text.secondary">Phone call recordings, transcribed into an operator/client dialogue.</Typography>
        </Box>
        <Chip size="small" variant="outlined" icon={<ShieldOutlinedIcon />} label="Recording is deleted after processing" sx={{ alignSelf: { xs: 'flex-start', sm: 'auto' }, color: 'text.secondary' }} />
      </Stack>

      <Stack spacing={3} component="main">
        <Card component="section" aria-label="Upload and transcribe a recording">
          <CardContent sx={{ p: { xs: 2.5, sm: 3 } }}>
            <Typography variant="h6" component="h2" sx={{ mb: 2 }}>Your recording</Typography>
            <Box
              onDragOver={e => { e.preventDefault(); setDragging(true); }}
              onDragLeave={() => setDragging(false)}
              onDrop={onDrop}
              sx={{
                border: '2px dashed',
                borderColor: dragging ? 'primary.main' : file ? 'primary.light' : 'divider',
                borderRadius: 2,
                bgcolor: dragging ? 'rgba(61, 90, 128, 0.06)' : '#fafbfc',
                transition: 'border-color 150ms ease, background-color 150ms ease',
                px: 2, py: 3, textAlign: 'center',
              }}
            >
              <input ref={fileInputRef} type="file" accept="audio/*,.wav,.mp3,.m4a,.ogg,.flac" onChange={onInput} aria-label="Choose an audio recording" style={{ display: 'none' }} />
              {file ? (
                <Stack spacing={1} sx={{ alignItems: 'center' }}>
                  <AudioFileOutlinedIcon color="primary" fontSize="large" />
                  <Typography fontWeight={600} sx={{ maxWidth: '100%', overflow: 'hidden', textOverflow: 'ellipsis', whiteSpace: 'nowrap' }} title={file.name}>{file.name}</Typography>
                  <Typography variant="body2" color="text.secondary">{formatSize(file.size)} · audio recording</Typography>
                  <Button size="small" onClick={() => fileInputRef.current?.click()}>Choose another file</Button>
                </Stack>
              ) : (
                <Stack spacing={1} sx={{ alignItems: 'center' }}>
                  <CloudUploadOutlinedIcon color="primary" fontSize="large" />
                  <Typography fontWeight={600}>Drag a recording here</Typography>
                  <Typography variant="body2" color="text.secondary">or</Typography>
                  <Button variant="outlined" onClick={() => fileInputRef.current?.click()}>Choose file</Button>
                  <Typography variant="caption" color="text.secondary">WAV, MP3, M4A, OGG, FLAC · mono or stereo · up to 250 MiB</Typography>
                </Stack>
              )}
            </Box>

            <FormControl component="fieldset" disabled={active} fullWidth sx={{ mt: 3 }}>
              <FormLabel component="legend" sx={{ mb: 1, fontWeight: 600 }}>How was the conversation recorded?</FormLabel>
              <RadioGroup value={audioMode} onChange={e => setAudioMode(e.target.value as AudioMode)}>
                {MODES.map(mode => (
                  <FormControlLabel
                    key={mode.value}
                    value={mode.value}
                    control={<Radio size="small" />}
                    sx={{ m: 0, py: 0.5, alignItems: 'center' }}
                    label={
                      <Box>
                        <Typography variant="body2" fontWeight={600}>{mode.label}</Typography>
                        <Typography variant="caption" color="text.secondary" sx={{ display: 'block' }}>{mode.hint}</Typography>
                      </Box>
                    }
                  />
                ))}
              </RadioGroup>
              {audioMode === 'stereo-split' && (
                <Box sx={{ mt: 1.5 }}>
                  <Typography variant="body2" fontWeight={600} sx={{ mb: 1 }}>Which channel is the operator?</Typography>
                  <ToggleButtonGroup
                    exclusive
                    size="small"
                    value={operatorChannel}
                    onChange={(_, value: 'left' | 'right' | null) => { if (value) setOperatorChannel(value); }}
                    aria-label="Operator channel"
                  >
                    <ToggleButton value="left">Left</ToggleButton>
                    <ToggleButton value="right">Right</ToggleButton>
                  </ToggleButtonGroup>
                  <Typography variant="caption" color="text.secondary" sx={{ display: 'block', mt: 1 }}>Use this mode only when different participants are on separate channels.</Typography>
                </Box>
              )}
            </FormControl>

            <Button
              fullWidth
              variant="contained"
              size="large"
              disabled={!file || active}
              onClick={processFile}
              startIcon={active ? <CircularProgress size={16} color="inherit" /> : undefined}
              sx={{ mt: 3 }}
            >
              {active ? 'Transcribing…' : status === 'done' ? 'Transcribe again' : 'Start transcription'}
            </Button>
            <Typography variant="caption" color="text.secondary" sx={{ display: 'block', mt: 1.5 }}>
              With voice-based separation, the first speaker is treated as the operator. You can swap roles later.
            </Typography>
          </CardContent>
        </Card>

        <Card component="section" aria-label="Transcript">
          <CardContent sx={{ p: { xs: 2.5, sm: 3 } }}>
            <Stack direction="row" sx={{ mb: 2, alignItems: 'center', justifyContent: 'space-between' }}>
              <Typography variant="h6" component="h2">Transcript</Typography>
              {status === 'done'
                ? <Chip size="small" color="success" label="Done" />
                : active
                  ? <Chip size="small" color="primary" label="Working" />
                  : <Chip size="small" variant="outlined" label="Waiting" sx={{ color: 'text.secondary' }} />}
            </Stack>

            {active && (
              <Box aria-live="polite" sx={{ mb: 1.5 }}>
                <Stack direction="row" sx={{ justifyContent: 'space-between', gap: 2, mb: 1 }}>
                  <Typography variant="body2">{progressCaption}</Typography>
                  <Typography variant="body2" color="text.secondary">{progressDetail}</Typography>
                </Stack>
                <LinearProgress variant={percent > 0 ? 'determinate' : 'indeterminate'} value={percent} />
              </Box>
            )}
            {active && (
              <Button size="small" color="inherit" onClick={cancelJob} sx={{ mb: 1.5 }}>Cancel</Button>
            )}

            {error && (
              <Alert
                severity="error"
                sx={{ mb: 2 }}
                action={file
                  ? <Button color="inherit" size="small" onClick={processFile}>Retry</Button>
                  : <Button color="inherit" size="small" onClick={() => fileInputRef.current?.click()}>Choose file</Button>}
              >
                <AlertTitle>Transcription failed</AlertTitle>
                {error}
              </Alert>
            )}

            {segments.length > 0 && (
              <FormControlLabel
                control={<Switch checked={rolesSwapped} onChange={e => setRolesSwapped(e.target.checked)} inputProps={{ 'aria-label': rolesSwapped ? 'Restore the original speaker roles' : 'Swap operator and client roles' }} />}
                label={<Typography variant="body2">Swap roles</Typography>}
                sx={{ mb: 1 }}
              />
            )}

            {segments.length === 0 && !error ? (
              <Box sx={{ textAlign: 'center', py: 6 }}>
                <ForumOutlinedIcon sx={{ fontSize: 40, color: 'text.disabled', mb: 1 }} />
                <Typography color="text.secondary">{active ? 'The first words will appear here' : 'Segments will appear here'}</Typography>
                <Typography variant="caption" color="text.secondary">Each phrase is labeled with its speaker and timestamp.</Typography>
              </Box>
            ) : (
              <Stack spacing={0.5} aria-live="polite" aria-label="Transcript segments">
                {segments.map((segment, index) => {
                  const operator = (segment.channel === 'operator') !== rolesSwapped;
                  return (
                    <ButtonBase
                      key={`${segment.channel}-${segment.start}-${index}`}
                      onClick={() => seek(segment.start)}
                      aria-label={`Jump to ${formatTime(segment.start)}: ${segment.text}`}
                      sx={{
                        display: 'flex', alignItems: 'flex-start', gap: 1.5, width: '100%',
                        textAlign: 'left', px: 1.5, py: 1.25, borderRadius: 2,
                        '&:hover': { bgcolor: 'action.hover' },
                      }}
                    >
                      <Typography component="time" variant="caption" sx={{ fontFamily: MONO_FONT, color: 'text.secondary', minWidth: 44, pt: 0.5 }}>{formatTime(segment.start)}</Typography>
                      <Chip
                        size="small"
                        label={operator ? 'Operator' : 'Client'}
                        sx={{
                          minWidth: 78, mt: 0.25,
                          bgcolor: operator ? 'rgba(61, 90, 128, 0.1)' : 'rgba(63, 143, 131, 0.12)',
                          color: operator ? 'primary.dark' : '#2c6b62',
                        }}
                      />
                      <Typography variant="body2" sx={{ whiteSpace: 'pre-wrap', flex: 1 }}>{segment.text}</Typography>
                    </ButtonBase>
                  );
                })}
              </Stack>
            )}

            {audioUrl && (
              <Stack direction="row" spacing={2} sx={{ mt: 2, pt: 2, borderTop: '1px solid', borderColor: 'divider', alignItems: 'center' }}>
                <IconButton
                  color="primary"
                  onClick={() => { const audio = audioRef.current; if (!audio) return; if (audio.paused) void audio.play(); else audio.pause(); }}
                  aria-label={isPlaying ? 'Pause recording' : 'Play recording'}
                >
                  {isPlaying ? <PauseIcon /> : <PlayArrowIcon />}
                </IconButton>
                <Slider
                  size="small"
                  aria-label="Seek position"
                  min={0}
                  max={duration || 0}
                  step={0.1}
                  value={Math.min(currentTime, duration || 0)}
                  onChange={(_, value) => seek(value as number)}
                  sx={{ flex: 1 }}
                />
                <Typography variant="caption" sx={{ fontFamily: MONO_FONT, color: 'text.secondary', whiteSpace: 'nowrap' }}>
                  {formatTime(currentTime)} / {formatTime(duration)}
                </Typography>
                <audio
                  ref={audioRef}
                  src={audioUrl}
                  style={{ display: 'none' }}
                  onTimeUpdate={e => setCurrentTime(e.currentTarget.currentTime)}
                  onLoadedMetadata={e => setDuration(e.currentTarget.duration || 0)}
                  onPlay={() => setIsPlaying(true)}
                  onPause={() => setIsPlaying(false)}
                />
              </Stack>
            )}

            {segments.length > 0 && (
              <Stack direction={{ xs: 'column', sm: 'row' }} sx={{ mt: 2, pt: 1.5, borderTop: '1px solid', borderColor: 'divider', justifyContent: 'space-between', gap: 0.5 }}>
                <Typography variant="caption" color="text.secondary">{segments.length} {segments.length === 1 ? 'segment' : 'segments'}</Typography>
                <Typography variant="caption" color="text.secondary">Click a segment to jump to it in the audio</Typography>
              </Stack>
            )}
          </CardContent>
        </Card>
      </Stack>

      <Typography component="footer" variant="caption" color="text.secondary" sx={{ display: 'block', textAlign: 'center', mt: 4 }}>
        Audio never leaves this machine.
      </Typography>
    </Container>
  );
}
