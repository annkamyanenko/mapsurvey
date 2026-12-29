#!/usr/bin/env python3
"""Authorized synthetic mandatory-pilot HTTP smoke. Creates ONE completed test
session; all invalid attempts occur in the same isolated anonymous cookie jar.
Usage: python3 verify_live_required_http.py https://HOST/surveys/UUID/
Or set MAPSURVEY_SMOKE_URL. Normal TLS verification; loopback HTTP permitted.
Prints actual test session id for exclusion; no admin credentials, data deletion,
other respondent records or local storage. DB count verified separately by owner.
"""
import argparse
import copy
import html.parser
import http.cookiejar
import json
import math
import os
import re
import urllib.error
import urllib.parse
import urllib.request

class Parsed(html.parser.HTMLParser):
    def __init__(self, source):
        super().__init__(convert_charrefs=True)
        self.source=source; self.section={}; self.form={}; self.controls={}; self.selected={}
        self.card_names=set(); self.required=set(); self.geo=[]; self.scripts={}; self.csrf=None
        self.completed_scope=None; self.error=False; self.sel=None; self.script=None
        self.feed(source)
    def handle_starttag(self, tag, attrs):
        a=dict(attrs)
        if a.get('id')=='section-data': self.section=a
        if tag=='form' and a.get('id')=='section_question_form': self.form=a
        if a.get('id')=='respondent-draft-complete': self.completed_scope=a.get('data-scope')
        if 'required-summary' in (a.get('class') or '').split() and a.get('role')=='alert': self.error=True
        if a.get('data-field-name'):
            name=a['data-field-name']; self.card_names.add(name)
            if a.get('data-required')=='true': self.required.add(name)
        if tag=='script' and a.get('id') in ('sq-forms-data','geo-answers-data'):
            self.script=a['id']; self.scripts[self.script]=''
        if tag=='input' and a.get('name') and 'disabled' not in a:
            name=a['name']; typ=a.get('type','text'); val=a.get('value','')
            if name=='csrfmiddlewaretoken': self.csrf=val
            elif 'geo-inp' in (a.get('class') or '').split(): self.geo.append((name,a.get('data-required')=='true'))
            elif typ in ('radio','checkbox') and val:
                self.controls.setdefault(name,(typ,val))
                if 'checked' in a: self.selected.setdefault(name,[]).append(val)
            elif typ=='text': self.controls.setdefault(name,('text','SMOKE_TEST_DO_NOT_USE text'))
        if tag=='textarea' and a.get('name') and 'disabled' not in a:
            self.controls.setdefault(a['name'],('text','SMOKE_TEST_DO_NOT_USE narrative'))
        if tag=='select' and a.get('name') and 'disabled' not in a: self.sel=a['name']
        if tag=='option' and self.sel and a.get('value') and 'disabled' not in a:
            self.controls.setdefault(self.sel,('select',a['value']))
            if 'selected' in a: self.selected.setdefault(self.sel,[]).append(a['value'])
    def handle_endtag(self,tag):
        if tag=='select': self.sel=None
        if tag=='script': self.script=None
    def handle_data(self,d):
        if self.script: self.scripts[self.script]+=d
    def data(self):
        return {k:self.controls[k][1] for k in sorted(self.card_names)}


def main():
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument('url',nargs='?',default=os.environ.get('MAPSURVEY_SMOKE_URL'))
    ap.add_argument('--lat',type=float);ap.add_argument('--lon',type=float)
    a=ap.parse_args()
    if not a.url: ap.error('Supply URL or MAPSURVEY_SMOKE_URL')
    url=a.url; u=urllib.parse.urlparse(url)
    assert u.scheme=='https' or (u.scheme=='http' and u.hostname in ('127.0.0.1','localhost','::1')), 'Use verified HTTPS or loopback HTTP'
    assert not u.username and not u.password, 'Do not pass credentials inside the URL'
    origin=f'{u.scheme}://{u.netloc}'
    def same(target):
        p=urllib.parse.urlparse(target)
        assert (p.scheme,p.netloc)==(u.scheme,u.netloc), 'Unexpected other-origin target'
        return target
    class SameOriginRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self,req,fp,code,msg,headers,newurl):
            same(newurl)
            assert req.get_method()=='GET', 'Unexpected POST redirect (HTMX expected)'
            return super().redirect_request(req,fp,code,msg,headers,newurl)
    jar=http.cookiejar.CookieJar()
    opener=urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar),SameOriginRedirect())
    opener.addheaders=[('User-Agent','MapSurvey authorized synthetic smoke/2.0'),('Accept-Language','ru')]
    def load(target, data=None, headers=None):
        with opener.open(urllib.request.Request(same(target),data=data,headers=headers or {}),timeout=30) as r:
            return same(r.geturl()),r.headers,Parsed(r.read().decode('utf-8'))
    def post(where,page,values):
        assert page.csrf and page.form.get('hx-post'),'Form/CSRF missing'
        target=same(urllib.parse.urljoin(where,page.form['hx-post']))
        fields={'csrfmiddlewaretoken':page.csrf,**values}
        return load(target,urllib.parse.urlencode(fields).encode(),{'HX-Request':'true','Referer':where,'Origin':origin,'Content-Type':'application/x-www-form-urlencoded'})
    def scope(page):
        return tuple(page.section.get(k) for k in ('data-session-id','data-draft-scope','data-draft-step'))
    def rejected(where,page,fields,label):
        _,headers,returned=post(where,page,fields)
        assert not headers.get('X-Mapsurvey-Draft-Saved') and not headers.get('HX-Redirect'), f'{label}: unexpected confirmation/completion'
        assert scope(returned)==scope(page) and returned.error, f'{label}: rejection not rendered on same step'
        print('PASS rejected:',label,flush=True)
        return returned
    def no_points(page):
        rows=json.loads(page.scripts['geo-answers-data'])
        assert isinstance(rows,dict) and not any(rows.values()), 'Invalid submission wrote point data'
    where,_,general=load(url); s=general.section
    assert s.get('data-layout')=='form' and all(scope(general)), 'Expected new isolated first section'
    print('SYNTHETIC SESSION ID:',s['data-session-id'],flush=True)
    assert len(general.card_names)==7 and general.required==general.card_names, 'Expected seven mandatory general cards'
    good_general=general.data(); bad_general=good_general.copy(); bad_general.pop(next(iter(bad_general)))
    rejected(where,general,bad_general,'general one missing')
    where,_,general2=load(url)
    assert scope(general2)==scope(general) and not general2.selected,'Rejected general POST changed stored selections'
    print('PASS rejected general answers not persisted',flush=True)
    _,hdr,map_page=post(where,general2,good_general)
    assert hdr.get('X-Mapsurvey-Draft-Saved')==s['data-draft-step'], 'Valid general POST not confirmed'
    assert map_page.section.get('data-layout')=='map' and scope(map_page)[:2]==scope(general)[:2] and scope(map_page)[2]!=scope(general)[2]
    where,_,map_page=load(url)
    assert scope(map_page)[:2]==scope(general)[:2] and map_page.section.get('data-layout')=='map', 'Resume did not retain map step'
    assert len(map_page.geo)==1 and map_page.geo[0][1], 'Expected one mandatory geometry input'
    name=map_page.geo[0][0]; forms=json.loads(map_page.scripts['sq-forms-data'])
    assert set(forms)=={name}, 'Expected one point form'
    card=Parsed(forms[name]); assert len(card.card_names)==14 and card.required==card.card_names, 'Expected fourteen mandatory child cards'
    child_values=card.data(); text_keys=[k for k in card.card_names if card.controls[k][0]=='text']; multi_keys=[k for k in card.card_names if card.controls[k][0]=='checkbox']
    assert text_keys and multi_keys, 'Expected text and multichoice'
    assert json.loads(map_page.section.get('data-popup-visibility-rules','{}'))=={}, 'Unexpected conditionals'
    # Use the displayed map center, not a hardcoded research coordinate. Override
    # only if needed; the new pilot precheck excludes refuse-outside boundaries.
    raw=map_page.source
    match=re.search(r'var\s+_initialMapState\s*=\s*\{\s*lat:\s*([-+\d.eE]+)\s*,\s*lng:\s*([-+\d.eE]+)',raw)
    lat=a.lat if a.lat is not None else float(map_page.section.get('data-map-lat') or (match.group(1) if match else 0))
    lon=a.lon if a.lon is not None else float(map_page.section.get('data-map-lng') or (match.group(2) if match else 0))
    assert math.isfinite(lat) and math.isfinite(lon) and -90<=lat<=90 and -180<=lon<=180
    props={k:[v] for k,v in child_values.items()}; props['question_id']=name
    def wire(properties):
        feature={'type':'Feature','geometry':{'type':'Point','coordinates':[lon,lat]},'properties':properties}
        return {name:json.dumps(feature,ensure_ascii=False).replace('|',r'\u007c')+'|'}
    no_points(map_page)
    returned=rejected(where,map_page,{},'map without point'); no_points(returned)
    bad=copy.deepcopy(props); bad.pop(next(iter(child_values))); returned=rejected(where,returned,wire(bad),'point one child missing'); no_points(returned)
    bad=copy.deepcopy(props); bad[text_keys[0]]=['   ']; returned=rejected(where,returned,wire(bad),'point whitespace text'); no_points(returned)
    bad=copy.deepcopy(props); bad[multi_keys[0]]=[]; returned=rejected(where,returned,wire(bad),'point empty multiselect'); no_points(returned)
    where,_,fresh=load(url)
    assert scope(fresh)==scope(map_page),'Rejected posts changed resume scope'; no_points(fresh)
    print('PASS rejected map attempts persisted zero points',flush=True)
    # This is the one intentional completed, clearly labeled synthetic record.
    _,hdr,_=post(where,fresh,wire(props))
    assert hdr.get('X-Mapsurvey-Draft-Saved')==scope(fresh)[2] and hdr.get('HX-Redirect'), 'Valid fourteen-answer point not confirmed'
    thanks_url=same(urllib.parse.urljoin(where,hdr['HX-Redirect']))
    _,_,thanks=load(thanks_url)
    assert thanks.completed_scope==scope(fresh)[1], 'Completion page not confirmed for the same session'
    print('PASS completion confirmed for session',s['data-session-id'],flush=True)
    print('SYNTHETIC COUNT: 1 session, 7 general values, 1 point, 14 child fields (expected 22 Answer rows; verify actual count in DB). Exclude this session from research.',flush=True)

if __name__=='__main__':main()
