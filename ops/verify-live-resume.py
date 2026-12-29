#!/usr/bin/env python3
"""One *incomplete synthetic* session; no point submission, no delete/purge.
Run from authorized host: python3 verify_live_http.py https://HOST/surveys/UUID/
TLS verification stays on. Use loopback HTTP only when permitted by config.
Record the printed session id for exclusion/authorized cleanup, not research.
"""
import argparse, html.parser, http.cookiejar, json, urllib.parse, urllib.request

class Parsed(html.parser.HTMLParser):
    def __init__(self, source):
        super().__init__(convert_charrefs=True); self.section={}; self.form={}; self.controls={}; self.card_names=set(); self.scripts={}; self.active=False; self.sel=None; self.script=None; self.feed(source)
    def handle_starttag(self, tag, attrs):
        a=dict(attrs)
        if a.get('id')=='section-data': self.section=a
        if tag=='form' and a.get('id')=='section_question_form': self.active=True; self.form=a
        if a.get('data-field-name'): self.card_names.add(a['data-field-name'])
        if tag=='script' and a.get('id') in ('sq-forms-data','geo-answers-data'): self.script=a['id']; self.scripts[self.script]=''
        if not self.active: return
        if tag=='input' and a.get('name') and 'disabled' not in a:
            name=a['name']; typ=a.get('type','text'); val=a.get('value','')
            if typ=='hidden' or typ in ('radio','checkbox') and val: self.controls.setdefault(name,val)
        if tag=='select' and a.get('name') and 'disabled' not in a: self.sel=a['name']
        if tag=='option' and self.sel and a.get('value') and 'disabled' not in a: self.controls.setdefault(self.sel,a['value'])
    def handle_endtag(self,tag):
        if tag=='form': self.active=False
        if tag=='select': self.sel=None
        if tag=='script': self.script=None
    def handle_data(self,d):
        if self.script: self.scripts[self.script]+=d

p=argparse.ArgumentParser(description=__doc__);p.add_argument('url');a=p.parse_args();url=a.url
u=urllib.parse.urlparse(url);assert u.scheme=='https' or (u.scheme=='http' and u.hostname in ('127.0.0.1','localhost','::1')), 'Use verified HTTPS or explicitly local HTTP'
jar=http.cookiejar.CookieJar();opener=urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar));opener.addheaders=[('User-Agent','MapSurvey authorized synthetic smoke/1.0'),('Accept-Language','ru')]
def load(target, data=None, headers=None):
    with opener.open(urllib.request.Request(target,data=data,headers=headers or {}),timeout=30) as r:
        return r.geturl(),r.headers,Parsed(r.read().decode('utf-8'))
where,_,general=load(url); s=general.section
assert s.get('data-layout')=='form', 'Expected first general form'
assert s.get('data-draft-scope') and s.get('data-draft-step') and s.get('data-session-id'), 'Private resume flag/session missing'
print('SYNTHETIC SESSION ID:',s['data-session-id'],flush=True)
assert len(general.card_names)==7, f'Expected seven general cards, got {len(general.card_names)}'
assert all(k in general.controls for k in general.card_names), 'Expected selectable value for each general item'
assert general.controls.get('csrfmiddlewaretoken'), 'CSRF missing'
posturl=urllib.parse.urljoin(where,general.form['hx-post']); assert urllib.parse.urlparse(posturl).netloc==u.netloc
_,hdr,map_page=load(posturl,urllib.parse.urlencode(general.controls).encode(),{'HX-Request':'true','Referer':where,'Origin':f'{u.scheme}://{u.netloc}','Content-Type':'application/x-www-form-urlencoded'})
assert hdr.get('X-Mapsurvey-Draft-Saved')==s['data-draft-step'], 'General POST not confirmed'
m=map_page.section
assert m.get('data-layout')=='map' and m['data-session-id']==s['data-session-id'] and m['data-draft-scope']==s['data-draft-scope'] and m['data-draft-step']!=s['data-draft-step']
_,_,reopen=load(url); r=reopen.section
assert r.get('data-layout')=='map' and r['data-session-id']==m['data-session-id'] and r['data-draft-scope']==m['data-draft-scope'] and r['data-draft-step']==m['data-draft-step'], 'Entry failed to resume'
forms=json.loads(reopen.scripts['sq-forms-data']); assert len(forms)==1,'Expected one point question'
card=Parsed(next(iter(forms.values()))); assert len(card.card_names)==14,'Expected 14 point fields'
assert json.loads(r.get('data-popup-visibility-rules','{}'))=={}, 'Wizard conditional visibility mismatch'
print('PASS: seven general answers, HTMX confirmed, same session and map step after reopening entry, one point question with 14 child fields. Incomplete fake session only; no mark saved, no response completion.')
