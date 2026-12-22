"""Track the Kitty resources and their occupied cells from the real PTY stream."""
import base64
import os
import random
import select
import time
import re
import signal
import struct
import termios
import zlib
from context_cases import message
from terminal_cases import READY,terminal
from transcript_cases import ALT,MAIN,BEGIN,END as FRAME_END,Grid,F6,DOWN,UP,returned

HOME=b'\x1b[H';END=b'\x1b[F'
PACKET=re.compile(rb'(?:\x1b\[(\d+);1H)?\x1b_G([a-zA-Z0-9=,]+)(?:;([a-zA-Z0-9+/=]+))?\x1b\\')


def text(s):return dict(type='text',text=s)


def png(width,height,seed=None):
    def chunk(name,data):
        return struct.pack('>I',len(data))+name+data+struct.pack('>I',zlib.crc32(name+data))
    header=struct.pack('>IIBBBBB',width,height,8,0,0,0,0)
    if seed is None:raw=bytes((width+1)*height)
    else:
        rng=random.Random(seed);raw=b''.join(b'\0'+rng.randbytes(width) for _ in range(height))
    image=b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',header)+chunk(b'IDAT',zlib.compress(raw))+chunk(b'IEND',b'')
    return dict(type='image',mimeType='image/png',data=base64.b64encode(image).decode())


class GraphicsGrid(Grid):
    def __init__(self,t):
        super().__init__(t);self.images={};self.placed={}
    def apply(self,body):
        self.uploads=[];self.deleted=[];self.moves=[];self.sizes=[]
        pending=None;parts=[];last_clear=body.rfind(b'\x1b[2K');first_clear=body.find(b'\x1b[')
        for match in PACKET.finditer(body):
            y,controls,data=match.groups();fields=controls.decode().split(',');p=dict(s.split('=') for s in fields)
            assert len(fields)==len(p)
            if pending is not None:
                assert not y and set(p)=={'m'} and data
                ident=pending
            else:
                ident=int(p['i']);assert 0<ident<=0x7fffffff and p['q']=='2'
                if p['a']=='d':
                    assert not y and not data and match.start()<first_clear and ident in self.images
                    assert set(p)=={'a','d','i','q'} and p['d'] in ('i','I')
                    self.placed.pop(ident);self.deleted.append((ident,p['d']))
                    if p['d']=='I':del self.images[ident]
                    continue
                assert match.start()>last_clear and p['C']=='1' and y
                assert ident not in self.placed and int(p['c'])>0 and int(p['r'])>0
                self.placed[ident]=(int(y),int(p['c']),int(p['r']),int(p.get('y','0')),int(p['h']) if 'h' in p else None)
                if p['a']=='p':
                    assert ident in self.images and not data;self.moves.append(ident);continue
                assert p['a']=='T' and p['f']=='100' and ident not in self.images and data
                parts=[];self.uploads.append(ident)
            assert 0<len(data)<=4096 and len(data)%4==0
            self.sizes.append(len(data));parts.append(data)
            if p.get('m')=='1':
                assert len(data)==4096;pending=ident
            else:
                assert p.get('m','0')=='0';pending=None
                encoded=b''.join(parts);base64.b64decode(encoded,validate=True);self.images[ident]=encoded
        assert pending is None and self.images.keys()==self.placed.keys()
        rows=super().apply(PACKET.sub(b'',body));cells=set()
        for row,cols,count,_,_ in self.placed.values():
            for y in range(row,row+count):
                assert y not in cells and 1<=y<=len(rows) and not rows[y-1],(y,rows)
                cells.add(y)
        return rows
    def released(self,start):
        block=bytes(self.t.data[start:]).split(MAIN,1)[0]
        commands=[m[2] for m in PACKET.finditer(block)]
        assert sorted(commands)==sorted(f'q=2,i={i},d=I,a=d'.encode() for i in self.images),commands
        assert b'\x1b[?25h' not in block
        self.placed.clear();self.images.clear()


class GraphicsCases:
    def test_pty_graphics_crop_overlay_resize_reuse_and_viewport_deletion(self):
        image=png(90,90,42);self.env.update(RHO_TERMINAL_IMAGES='kitty',TERM_PROGRAM='kitty')
        blocks=[text('甲한あ\n'),image,text('\nafter\n'+'tail\n'*12+'last')]
        log=self.context_log([message('u',None,'user',blocks)]);before=log.read_bytes()
        with terminal(self,'--session','context') as t:
            t.until(READY);t.size(14,6);t.until(READY);g=GraphicsGrid(t);g.frame(F6);self.assertFalse(g.images)
            self.assertEqual(g.frame(b'\r')[1],'甲한あ');ident,=g.uploads
            self.assertGreater(len(g.sizes),1);self.assertEqual(g.images[ident],image['data'].encode())
            self.assertEqual(g.placed[ident],(3,12,3,0,45))
            g.frame(DOWN);self.assertEqual(g.placed[ident],(2,12,4,0,60));self.assertEqual(g.deleted,[(ident,'i')])
            g.frame(DOWN);self.assertEqual(g.placed[ident],(2,12,4,15,60));self.assertFalse(g.uploads);self.assertEqual(g.moves,[ident])
            g.frame(b'?');self.assertFalse(g.images);self.assertEqual(g.deleted,[(ident,'I')])
            g.frame(b'?');ident,=g.uploads;self.assertEqual(g.placed[ident],(2,12,4,15,60))
            t.size(14,10);g.frame();self.assertTrue(g.full);self.assertEqual(g.deleted,[(ident,'I')])
            self.assertEqual(g.frame(HOME)[8],'after');ident,=g.images;self.assertEqual(g.placed[ident],(3,12,6,0,None))
            g.frame(b'?');self.assertEqual(g.placed[ident],(7,12,2,60,30));self.assertFalse(g.uploads)
            t.size(10,8);g.frame();self.assertFalse(g.images);self.assertTrue(g.full)
            g.frame(b'?');ident,=g.images;self.assertEqual(g.placed[ident],(3,8,4,0,None))
            self.assertIn('last',g.frame(END));self.assertFalse(g.images);self.assertEqual(g.deleted,[(ident,'I')])
            g.frame(HOME);ident,=g.images;g.frame(b'\r');self.assertFalse(g.placed);self.assertEqual(g.deleted,[(ident,'I')])
            t.send(F6);returned(t);t.send(b'\x04')
        self.assertEqual(log.read_bytes(),before);self.assertNotIn(b'\x1b_G',t.data.split(MAIN)[-1])

    def test_pty_graphics_structured_blocks_only_and_first_four_uploads(self):
        images=[png(10,10,i) for i in range(5)];self.env['RHO_TERMINAL_IMAGES']='kitty'
        blocks=[text('[image]'),images[0],text('あ'),images[1],images[2],images[3],text('끝'),images[4]]
        self.context_log([message('u',None,'user',blocks)])
        with terminal(self,'--session','context',term='xterm-kitty') as t:
            t.until(READY);t.size(10,24);t.until(READY);g=GraphicsGrid(t);g.frame(F6);rows=g.frame(b'\r')
            self.assertEqual(list(g.images.values()),[i['data'].encode() for i in images[:4]])
            self.assertEqual([p[0] for p in g.placed.values()],[3,8,12,16]);self.assertEqual(rows[1],'[image]')
            self.assertEqual(rows[6],'あ');self.assertEqual(rows[19],'끝[image]')
            start=t.mark;t.send(F6);returned(t);g.released(start);t.send(b'\x04')
        self.assertNotIn(images[4]['data'].encode(),t.data)

    def test_pty_graphics_resize_keeps_the_top_pixel_range_and_one_row_does_not_overflow(self):
        self.env['RHO_TERMINAL_IMAGES']='kitty'
        self.context_log([message('u',None,'user',[text('top'),png(120,120),text('bottom\n'+'rest\n'*8)])])
        with terminal(self,'--session','context',term='xterm-kitty') as t:
            t.until(READY);t.size(42,8);t.until(READY);g=GraphicsGrid(t);g.frame(F6);g.frame(b'\r')
            for _ in range(8):g.frame(DOWN)
            self.assertEqual(list(g.placed.values()),[(2,40,6,42,36)])
            t.size(22,8);g.frame();self.assertEqual(list(g.placed.values()),[(2,20,6,36,72)])
            t.size(1,1);g.frame();self.assertEqual(list(g.placed.values()),[(1,1,1,0,None)])
            t.size(40,8);g.frame();self.assertEqual(list(g.placed.values()),[(2,38,6,0,38)])
            t.send(F6);returned(t);t.send(b'\x04')

    def test_pty_graphics_independent_release_and_change_detail_in_one_read(self):
        self.env.update(RHO_TERMINAL_IMAGES='kitty',TERM_PROGRAM='kitty')
        a,b,c=[png(12,12,i) for i in range(3)]
        self.context_log([message('u',None,'user',[c]),message('s','u','user',[a,b,text('one\ntwo\nthree')])])
        with terminal(self,'--session','context') as t:
            t.until(READY);t.size(10,7);t.until(READY);g=GraphicsGrid(t);g.frame(F6);g.frame(b'\r');first,second=g.images
            for _ in range(4):g.frame(DOWN)
            self.assertEqual(g.deleted,[(first,'I'),(second,'i')]);self.assertEqual(g.moves,[second]);self.assertFalse(g.uploads)
            g.frame(b'\r'+UP+b'\r');self.assertTrue(g.full);self.assertEqual(g.deleted,[(second,'I')])
            self.assertEqual(list(g.images.values()),[c['data'].encode()]);start=t.mark;t.send(F6);returned(t);g.released(start);t.send(b'\x04')

    def test_pty_graphics_trailing_line_breaks_have_their_own_last_row(self):
        self.env.update(RHO_TERMINAL_IMAGES='kitty',TERM_PROGRAM='kitty')
        for i,(tail,count) in enumerate((('',2),('\n',3),('\r\n',3),('\n\n',4))):
            name=f'lines{i}';blocks=[png(20,2)]+([text(tail)] if tail else [])
            self.context_log([message('u',None,'user',blocks)],name=name)
            with terminal(self,'--session',name) as t:
                t.until(READY);t.size(42,3);t.until(READY);g=GraphicsGrid(t);g.frame(F6)
                self.assertIn(f'1/{count}',g.frame(b'\r')[0]);self.assertIn(f'{count}/{count}',g.frame(END)[0])
                self.assertEqual(bool(g.placed),not tail);t.send(F6);returned(t);t.send(b'\x04')

    def test_pty_graphics_boundaries_preserve_fallback_and_only_show_whole_markers(self):
        self.env.update(RHO_TERMINAL_IMAGES='kitty',TERM_PROGRAM='wezterm')
        huge=png(2048,2049);large=png(501,501,17);small=png(4,4)
        rows=[message('u',None,'user',[text('a'*(65536-7)),small,text('clipped')]),
              message('a','u','assistant',[dict(type='toolCall',name='read',id='im',arguments={'path':'never'})],stopReason='toolUse'),
              message('r','a','toolResult',[text('one'),huge,large,text('two'),small,text('three')],toolName='read',toolCallId='im')]
        log=self.context_log(rows);before=log.read_bytes()
        with terminal(self,'--session','context','--block-images') as t:
            t.until(READY);t.size(40,24);t.until(READY);g=GraphicsGrid(t);g.frame(F6);body=g.frame(b'\r')
            self.assertEqual(body[1],'read: one[image][image]two');self.assertIn('three',body)
            self.assertEqual(list(g.images.values()),[small['data'].encode()]);g.frame(b'\r');self.assertFalse(g.images)
            g.frame(HOME);self.assertIn('[clipped]',g.frame(b'\r')[0]);g.frame(END);self.assertFalse(g.images)
            t.send(F6);returned(t);t.send(b'\x04')
        self.assertEqual(log.read_bytes(),before);self.assertNotIn(large['data'].encode(),t.data);self.assertNotIn(huge['data'].encode(),t.data)

    def test_pty_graphics_opt_in_is_required_even_for_a_known_terminal(self):
        image=png(8,8);self.env['TERM_PROGRAM']='kitty';self.context_log([message('a',None,'user',[image])])
        with terminal(self,'--session','context',term='xterm-kitty') as t:
            t.until(READY);g=Grid(t);g.frame(F6);self.assertEqual(g.frame(b'\r')[1],'[image]')
            t.send(F6);returned(t);t.send(b'\x04')
        self.assertNotIn(b'\x1b_G',t.data);self.assertNotIn(image['data'].encode(),t.data)

    def test_pty_graphics_a_slow_reader_making_progress_keeps_the_session_and_draft(self):
        self.env.update(RHO_TERMINAL_IMAGES='kitty',TERM_PROGRAM='kitty')
        image=png(384,384,42);self.context_log([message('u',None,'user',[image])])
        with terminal(self,'--session','context') as t:
            t.until(READY);t.send(b'draft');g=GraphicsGrid(t);g.frame(F6);t.send(b'\r');t.until(BEGIN);start=t.mark
            until=time.monotonic()+1.3
            while time.monotonic()<until:
                if select.select([t.master],[],[],.2)[0]:t.data.extend(os.read(t.master,1024))
                time.sleep(.02)
            t.until(FRAME_END);g.apply(bytes(t.data[start:t.mark-len(FRAME_END)]))
            self.assertEqual(list(g.images.values()),[image['data'].encode()])
            start=t.mark;t.send(F6);returned(t,b'draft');g.released(start);t.send(b'\x03\x04')

    def test_pty_graphics_stopped_reader_can_recover_after_preview_idle_deadline(self):
        self.env.update(RHO_TERMINAL_IMAGES='kitty',TERM_PROGRAM='kitty')
        self.context_log([message('u',None,'user',[png(384,384,42)])])
        with terminal(self,'--session','context') as t:
            t.until(READY);t.send(b'private');g=Grid(t);g.frame(F6);t.send(b'\r');t.until(BEGIN);start=t.mark
            t.until(b'\x1b_Gq=2,i=');time.sleep(1.25) # past the upload deadline but within the cleanup deadline
            t.until(FRAME_END);partial=bytes(t.data[start:t.mark]);ident=re.search(rb'\x1b_Gq=2,i=(\d+),',partial)[1]
            self.assertIn(b'\x1b_Gq=2,i='+ident+b',d=I,a=d\x1b\\',partial)
            self.assertEqual(g.frame()[1],'[image]');self.assertTrue(g.full)
            t.send(F6);returned(t,b'private');t.send(b'\x03\x04')

    def test_pty_graphics_pending_input_breaks_backpressure_and_redraws_as_text(self):
        self.env.update(RHO_TERMINAL_IMAGES='kitty',TERM_PROGRAM='kitty')
        image=png(384,384,42);self.context_log([message('u',None,'user',[image,text('\u0301more')])])
        with terminal(self,'--session','context') as t:
            t.until(READY);t.size(8,8);t.until(READY);t.send(b'draft');g=Grid(t);g.frame(F6);t.send(b'\r');t.until(BEGIN);start=t.mark
            t.until(b'\x1b_Gq=2,i=');t.send(b'\x1b[?1;2c');t.until(FRAME_END)
            partial=bytes(t.data[start:t.mark]);ident=re.search(rb'\x1b_Gq=2,i=(\d+),',partial)[1]
            self.assertIn(b'\x1b_Gq=2,i='+ident+b',d=I,a=d\x1b\\',partial)
            self.assertLess(len(partial),len(image['data']));self.assertEqual(g.frame()[1:3],['[image]\u0301','more'])
            t.until(b'\x1b[>4;2m');t.send(F6);returned(t,b'draft');t.send(b'\x03\x04')

    def test_pty_graphics_signal_and_suspend_release_images_on_the_correct_screen(self):
        self.env.update(RHO_TERMINAL_IMAGES='kitty',TERM_PROGRAM='ghostty')
        self.context_log([message('u',None,'user',[png(12,8)])])
        with terminal(self,'--session','context',status=143) as t:
            t.until(READY);g=GraphicsGrid(t);g.frame(F6);g.frame(b'\r');self.assertEqual(len(g.images),1)
            start=t.mark;t.send(b'\x1a');t.stopped();t.until(MAIN);g.released(start)
            self.assertEqual(t.original,termios.tcgetattr(t.slave));t.proc.send_signal(signal.SIGCONT);t.until(ALT)
            g.frame();self.assertEqual(len(g.uploads),1);start=t.mark;t.proc.send_signal(signal.SIGTERM)
        g.released(start);self.assertEqual(t.data.count(MAIN),2);self.assertNotIn(b'\x1b_G',t.data.split(MAIN)[-1])

    def test_pty_graphics_iterm_multiplexer_and_disabled_modes_stay_text_only(self):
        image=png(10,5);blocks=[text('前'),image,text('後\n한글\n\x1b_Gfake\x1b\\\x1b]1337;File=fake\x07')]
        log=self.context_log([message('a',None,'user',blocks),message('b','a','user','next')]);before=log.read_bytes()
        env=self.env
        for term,overrides in [('xterm-kitty',dict(RHO_TERMINAL_IMAGES='0')),('xterm-kitty',dict(TMUX='mux')),
                               ('tmux-256color',{}),('screen-256color',{}),('xterm-256color',dict(TERM_PROGRAM='iTerm.app')),
                               ('xterm-256color',dict(ITERM_SESSION_ID='fake',KITTY_WINDOW_ID='9')),
                               ('xterm-256color',dict(TERM_PROGRAM='',KITTY_WINDOW_ID='9')),
                               ('xterm-256color',dict(TERM_PROGRAM='unknown',KITTY_WINDOW_ID='9'))]:
            self.env={**env,'RHO_TERMINAL_IMAGES':'kitty','TERM_PROGRAM':'kitty',**overrides}
            with terminal(self,'--session','context',term=term) as t:
                t.until(READY);t.size(22,7);t.until(READY);g=Grid(t);g.frame(F6);body=g.frame(UP+b'\r')
                self.assertEqual(body[1],'前[image]後');self.assertEqual(body[2],'한글')
                g.frame(b'?');t.size(8,5);g.frame();g.frame(b'?');g.frame(b'\r');t.size(20,3);g.frame()
                self.assertEqual(g.frame(END)[1],'>U next');t.send(F6);returned(t);t.send(b'\x04')
            for hidden in (b'\x1b_G',b'\x1b]1337;',image['data'].encode()):self.assertNotIn(hidden,t.data)
        self.env=env;self.assertEqual(log.read_bytes(),before)
